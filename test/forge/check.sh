#!/usr/bin/env bash
# Checks of the forge package (docs/forge.md#tests), run on pull requests:
#   1. renders every Application of the forge, as with the forge turned on;
#   2. validates the manifests against the Kubernetes API: schemas with kubeconform (strict),
#      then the rules schemas do not carry (unique container, volume and port names in a pod,
#      volume mounts that resolve), which the API server enforces and Argo CD reports at sync;
#   3. applies the forge's policies (no privileged pod, Pod Security level of each namespace) with
#      the Kyverno CLI, and checks that a privileged pod would be refused;
#   4. checks that pinned versions agree (tools image, Forgejo image of the backup and sidecar);
#   5. checks the workflow rule of the template (no `container:` or `services:`);
#   6. lints the scripts and tests the restore layout on a synthetic dump;
#   7. generates BuildKit certificates and checks them.
# The permission tests of the accounts (test/forge/accounts.sh) need Docker and run apart.
#
# Requires: helm, yq (v4), kubeconform, kyverno, shellcheck, python3 (>= 3.12), openssl. Needs
# network access to the chart repositories and to the CRD schema catalog.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT

forge_apps=(forgejo buildkit forgejo-runner forge-backup forge-config renovate)
fail() { echo "FAIL: $*" >&2; exit 1; }

echo "==> Render the forge's Applications"
for name in "${forge_apps[@]}"; do
  app="$(yq ".applications.\"$name\"" "$root/apps/values.yaml")"
  [[ "$app" != "null" ]] || fail "applications.$name is missing from apps/values.yaml"
  [[ "$(yq '.enabled' <<<"$app")" == "false" ]] || fail "applications.$name must be off by default"
  namespace="$(yq '.namespace' <<<"$app")"
  release="$(yq ".releaseName // \"$name\"" <<<"$app")"
  values=()
  [[ -f "$root/values/$name/values.yaml" ]] && values+=(--values "$root/values/$name/values.yaml")
  if [[ "$(yq '.chart != null' <<<"$app")" == "true" ]]; then
    repo="$(yq '.chart.repoURL' <<<"$app")"
    chart="$(yq '.chart.name' <<<"$app")"
    version="$(yq '.chart.version' <<<"$app")"
    if [[ "$repo" == *://* ]]; then chart_ref=("$chart" --repo "$repo"); else chart_ref=("oci://$repo/$chart"); fi
    helm template "$release" "${chart_ref[@]}" --version "$version" --namespace "$namespace" \
      --api-versions operator.victoriametrics.com/v1beta1/VMRule ${values[@]+"${values[@]}"} \
      > "$out/$name.yaml" 2>/dev/null
  else
    helm lint --strict "$root/$(yq '.path' <<<"$app")" > /dev/null
    helm template "$release" "$root/$(yq '.path' <<<"$app")" --namespace "$namespace" \
      --api-versions operator.victoriametrics.com/v1beta1/VMRule ${values[@]+"${values[@]}"} \
      > "$out/$name.yaml"
  fi
  # Resources rendered without a namespace land in the Application's.
  yq -i "(select(.metadata != null and .metadata.namespace == null) | .metadata.namespace) = \"$namespace\"" \
    "$out/$name.yaml"
  echo "--> $name ($namespace): $(yq -N '.kind' "$out/$name.yaml" | sort | uniq -c | xargs)"
done

echo "==> Expected content"
yq -e 'select(.kind == "VMRule" and .metadata.name == "forge-backup")' "$out/forge-backup.yaml" > /dev/null \
  || fail "forge-backup renders no VMRule"
for cronjob in forge-backup forge-restore-test forge-restore; do
  yq -e "select(.kind == \"CronJob\" and .metadata.name == \"$cronjob\")" "$out/forge-backup.yaml" > /dev/null \
    || fail "forge-backup renders no CronJob $cronjob (technocomplex creates its Jobs from it)"
done
[[ "$(yq 'select(.kind == "CronJob" and .metadata.name == "forge-restore") | .spec.suspend' "$out/forge-backup.yaml")" == "true" ]] \
  || fail "the CronJob forge-restore must be suspended"
[[ "$(yq 'select(.kind == "CronJob") | .spec.concurrencyPolicy' "$out/forgejo-runner.yaml")" == "Forbid" ]] \
  || fail "the runner must run one job at a time"
yq -e 'select(.kind == "CronJob" and .metadata.name == "forge-config")' "$out/forge-config.yaml" > /dev/null \
  || fail "forge-config renders no CronJob forge-config (technocomplex creates its Jobs from it)"
yq -e 'select(.kind == "ConfigMap" and .metadata.name == "forge-config") | .data["config.json"] | from_json | .accounts.dev' \
  "$out/forge-config.yaml" > /dev/null || fail "forge-config renders no configuration with the accounts"

cat "$out"/*.yaml > "$out/all.yaml"

echo "==> Kubernetes API rules"
# shellcheck source=test/lib/kubeconform-args.sh
source "$root/test/lib/kubeconform-args.sh"
kubeconform "${kubeconform_args[@]}" "$out/all.yaml"
# kubeconform validates schemas only: the API server also refuses a name used twice in a pod.
python3 "$root/test/lib/pod_rules.py" --self-test
yq -o=json -I=0 '.' "$out/all.yaml" > "$out/all.json"
python3 "$root/test/lib/pod_rules.py" "$out/all.json" \
  || fail "a pod template breaks a rule of the Kubernetes API"

echo "==> Policies"
kyverno apply "$root/test/forge/policies.yaml" --resource "$out/all.yaml" --remove-color \
  > "$out/kyverno.txt" 2>&1 || { cat "$out/kyverno.txt" >&2; fail "the forge's manifests break a policy"; }
summary="$(grep -E '^pass: [0-9]+, fail: [0-9]+' "$out/kyverno.txt" | tail -1)"
echo "    $summary"
if [[ ! "$summary" =~ fail:\ 0,.*error:\ 0, ]] || [[ "$summary" =~ ^pass:\ 0, ]]; then
  cat "$out/kyverno.txt" >&2
  fail "policy failures or errors"
fi
# The policies themselves refuse what they must.
cat > "$out/bad.yaml" <<'POD'
apiVersion: v1
kind: Pod
metadata:
  name: privileged
  namespace: buildkit
spec:
  containers:
    - name: c
      image: example.com/image:1.0.0
      securityContext:
        privileged: true
POD
if kyverno apply "$root/test/forge/policies.yaml" --resource "$out/bad.yaml" --remove-color \
  > "$out/bad.txt" 2>&1 && grep -qE '^pass: [0-9]+, fail: 0,' "$out/bad.txt"; then
  cat "$out/bad.txt" >&2
  fail "a privileged pod passes the policies"
fi
echo "    a privileged pod is refused"

echo "==> Pinned versions agree"
tools_tag="$(yq '.toolsImage.tag' "$root/charts/forgejo-runner/values.yaml")"
[[ "$tools_tag" == "$(cat "$root/images/forge-runner/VERSION")" ]] \
  || fail "charts/forgejo-runner toolsImage.tag ($tools_tag) differs from images/forge-runner/VERSION"
forgejo_chart="$(yq '.applications.forgejo.chart.version' "$root/apps/values.yaml")"
app_version="$(helm show chart oci://code.forgejo.org/forgejo-helm/forgejo --version "$forgejo_chart" 2>/dev/null | yq '.appVersion')"
for image in \
  "$(yq '.forgejo.image.tag' "$root/charts/forge-backup/values.yaml")" \
  "$(yq '.extraContainers[] | select(.name == "register-runner") | .image | sub(".*:", "")' "$root/values/forgejo/values.yaml")"; do
  [[ "$image" == "$app_version-rootless" ]] \
    || fail "Forgejo image $image differs from the forgejo chart's version ($app_version-rootless)"
done
echo "    tools image $tools_tag, Forgejo $app_version"

echo "==> Workflow rule: no container: or services:"
mapfile -t workflows < <(find "$root/template" -path '*/workflows/*' -type f)
if ((${#workflows[@]})) && grep -nE '^\s*(container|services)\s*:' "${workflows[@]}"; then
  fail "a template workflow uses container: or services:, which the forge's runner cannot run"
fi
echo "    ${#workflows[@]} workflows checked"

echo "==> Scripts"
shellcheck "$root"/scripts/forge/*.sh "$root"/charts/forge-backup/scripts/*.sh \
  "$root"/images/forge-runner/bin/* "$root"/test/forge/*.sh "$root"/test/lib/*.sh
python3 -c 'import ast, sys; [ast.parse(open(f).read(), f) for f in sys.argv[1:]]' "$root"/charts/forge-backup/scripts/*.py \
  "$root"/charts/forge-config/scripts/*.py "$root"/scripts/forge/*.py "$root"/test/forge/*.py
python3 "$root/test/forge/restore_layout_test.py"

echo "==> BuildKit certificates"
"$root/scripts/forge/buildkit-certs.sh" "$out/certs" > /dev/null
openssl verify -CAfile "$out/certs/ca.pem" "$out/certs/server.pem" "$out/certs/client.pem"
openssl x509 -in "$out/certs/client.pem" -noout -ext extendedKeyUsage | grep -q 'TLS Web Client' \
  || fail "the client certificate is not for client authentication"

echo "OK: the forge package renders and passes its checks"
