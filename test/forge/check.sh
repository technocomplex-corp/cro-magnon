#!/usr/bin/env bash
# Checks of the forge package (docs/forge.md#tests), run on pull requests:
#   1. renders every Application of the forge, as with the forge turned on;
#   2. validates the manifests against the Kubernetes API: schemas with kubeconform (strict),
#      then the rules schemas do not carry (unique container, volume and port names in a pod,
#      volume mounts that resolve), which the API server enforces and Argo CD reports at sync;
#   3. applies the forge's policies (no privileged pod but the runner's Docker-in-Docker sidecar,
#      Pod Security level of each namespace) with the Kyverno CLI, and checks that they refuse a
#      privileged pod elsewhere and any other privileged container in the runner's namespace;
#   4. checks that pinned versions agree (tools image, Forgejo image of the backup and sidecar);
#   5. lints the scripts and tests the restore layout on a synthetic dump;
#   6. generates BuildKit certificates and checks them.
# The permission tests of the accounts (test/forge/accounts.sh) need Docker and run apart.
#
# Requires: helm, yq (v4), kubeconform, kyverno, shellcheck, python3 (>= 3.12), openssl. Needs
# network access to the chart repositories and to the CRD schema catalog.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT

forge_apps=(forgejo buildkit forgejo-runner forge-backup forge-config renovate)
# As on a cluster with the `keda` Application on: the runner's default mode (auto) is then keda.
keda_api=(--api-versions keda.sh/v1alpha1/ScaledJob --api-versions keda.sh/v1alpha1/TriggerAuthentication)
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
      --api-versions operator.victoriametrics.com/v1beta1/VMRule "${keda_api[@]}" ${values[@]+"${values[@]}"} \
      > "$out/$name.yaml" 2>/dev/null
  else
    helm lint --strict "$root/$(yq '.path' <<<"$app")" > /dev/null
    helm template "$release" "$root/$(yq '.path' <<<"$app")" --namespace "$namespace" \
      --api-versions operator.victoriametrics.com/v1beta1/VMRule "${keda_api[@]}" ${values[@]+"${values[@]}"} \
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
# The runner in its default mode, KEDA: one Job per waiting job, at most keda.maxJobs at once. Its
# pod template is also written out as a plain Job, so that the policies and the API rules below,
# which know the pod templates of Kubernetes' own kinds only, check it.
yq -e 'select(.kind == "ScaledJob" and .metadata.name == "forgejo-runner")' "$out/forgejo-runner.yaml" > /dev/null \
  || fail "the runner renders no ScaledJob in its default mode with KEDA in the cluster"
yq -e 'select(.kind == "CronJob")' "$out/forgejo-runner.yaml" > /dev/null 2>&1 \
  && fail "the runner renders a CronJob next to its ScaledJob"
[[ "$(yq 'select(.kind == "ScaledJob") | .spec.minReplicaCount' "$out/forgejo-runner.yaml")" == "0" ]] \
  || fail "the runner must have no pod while no job waits (minReplicaCount 0)"
[[ "$(yq 'select(.kind == "ScaledJob") | .spec.maxReplicaCount' "$out/forgejo-runner.yaml")" =~ ^[1-9][0-9]*$ ]] \
  || fail "the runner's ScaledJob has no cap (maxReplicaCount)"
[[ "$(yq 'select(.kind == "ScaledJob") | .spec.rollout.strategy' "$out/forgejo-runner.yaml")" == "gradual" ]] \
  || fail "a change of the ScaledJob must not delete the running CI jobs (rollout gradual)"
yq 'select(.kind == "ScaledJob") | {"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": .metadata.name + "-scaledjob", "namespace": .metadata.namespace}, "spec": .spec.jobTargetRef}' \
  "$out/forgejo-runner.yaml" > "$out/forgejo-runner-scaledjob-pod.yaml"
# Without KEDA in the cluster, the default mode (auto) falls back to the CronJob: one job at a time.
helm template forgejo-runner "$root/charts/forgejo-runner" --namespace forgejo-runner \
  | yq '(select(.metadata != null and .metadata.namespace == null) | .metadata.namespace) = "forgejo-runner"' \
  | yq 'select(.kind == "CronJob")' > "$out/forgejo-runner-cronjob.yaml"
[[ "$(yq '.spec.concurrencyPolicy' "$out/forgejo-runner-cronjob.yaml")" == "Forbid" ]] \
  || fail "the runner's CronJob must run one job at a time"
for template in "$out/forgejo-runner-scaledjob-pod.yaml:.spec.template" "$out/forgejo-runner-cronjob.yaml:.spec.jobTemplate.spec.template"; do
  [[ "$(yq "${template#*:}.spec.initContainers[] | select(.name == \"dind\") | .restartPolicy" "${template%%:*}")" == "Always" ]] \
    || fail "the runner's Docker daemon must be a native sidecar (init container dind, restartPolicy Always), in ${template%%:*}"
done
runner_labels="$(yq '[.labels[] | sub(":.*", "")] | join(",")' "$root/charts/forgejo-runner/values.yaml")"
registered="$(yq '.extraContainers[] | select(.name == "register-runner") | .env[] | select(.name == "RUNNER_LABELS") | .value' \
  "$root/values/forgejo/values.yaml")"
[[ "$runner_labels" == "$registered" ]] \
  || fail "Forgejo registers the runner with labels $registered, the runner has $runner_labels"
[[ "$(yq '.applications."forgejo-runner".namespaceLabels."pod-security.kubernetes.io/enforce"' "$root/apps/values.yaml")" == "privileged" ]] \
  || fail "the namespace forgejo-runner must be labelled privileged for the Docker-in-Docker sidecar"
yq -e 'select(.kind == "CronJob" and .metadata.name == "forge-config")' "$out/forge-config.yaml" > /dev/null \
  || fail "forge-config renders no CronJob forge-config (technocomplex creates its Jobs from it)"
yq -e 'select(.kind == "ConfigMap" and .metadata.name == "forge-config") | .data["config.json"] | from_json | .accounts.dev' \
  "$out/forge-config.yaml" > /dev/null || fail "forge-config renders no configuration with the accounts"

# Every document of every file, a file that does not start with `---` included.
yq ea 'select(. != null)' "$out"/*.yaml > "$out/all.txt"
mv "$out/all.txt" "$out/all.yaml"

echo "==> Kubernetes API rules"
# shellcheck source=test/lib/kubeconform-args.sh
source "$root/test/lib/kubeconform-args.sh"
kubeconform_check "$out/all.yaml"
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
# The policies themselves refuse what they must: a privileged pod outside the runner's namespace,
# even the Docker daemon's, and any other privileged container in it.
refused() {
  local what="$1" file="$2"
  if kyverno apply "$root/test/forge/policies.yaml" --resource "$file" --remove-color \
    > "$out/bad.txt" 2>&1 && grep -qE '^pass: [0-9]+, fail: 0,' "$out/bad.txt"; then
    cat "$out/bad.txt" >&2
    fail "$what passes the policies"
  fi
  echo "    $what is refused"
}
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
refused "a privileged pod" "$out/bad.yaml"
yq '.metadata.namespace = "buildkit"' "$out/forgejo-runner-scaledjob-pod.yaml" > "$out/bad.yaml"
refused "the runner's pod outside its namespace" "$out/bad.yaml"
yq '.spec.template.spec.containers[0].securityContext.privileged = true' \
  "$out/forgejo-runner-scaledjob-pod.yaml" > "$out/bad.yaml"
refused "a privileged runner container" "$out/bad.yaml"
yq '(.spec.template.spec.initContainers[] | select(.name == "dind") | .image) = "example.com/image:1.0.0"' \
  "$out/forgejo-runner-scaledjob-pod.yaml" > "$out/bad.yaml"
refused "a privileged sidecar of another image" "$out/bad.yaml"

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
