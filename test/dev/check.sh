#!/usr/bin/env bash
# Checks of Dev's package (docs/dev.md#tests), run on pull requests, with no cluster:
#   1. the dev Application: off by default and then not rendered; turned on, its chart, namespace
#      (`restricted`), wave (after the forge) and no resources finalizer (its home volume); its
#      ExternalSecrets with External Secrets on, its backup declaration and charts/backup with
#      `backup: true`;
#   2. charts/dev rendered with the factory's defaults and an instance's values, and validated
#      (kubeconform, the API server's pod rules); the values an instance must give are refused when
#      missing (images, pairing address) or unpinned (latest), and the values of the AppImage image
#      refused (the runtime's Ingress, the public address, shmSize); the main values: the console's
#      image, the parts turned off, one Ingress per host set and none for the runtime (no browser
#      client), no public address, no shared memory nor Chromium setting, the pairing Service and
#      its port, the pairing address (its port added once, for the runtime and the console alike),
#      the forge's Service, resources, the home kept, the agents' automatic updates off
#      (DISABLE_AUTOUPDATER, OPENCODE_DISABLE_AUTOUPDATE, never DISABLE_UPDATES);
#   3. Pod Security `restricted` on every render (Kyverno CLI), and the policy refuses a pod that
#      breaks it;
#   4. the Secrets: the ExternalSecrets of values/dev/external-secrets.yaml give the Secrets and keys
#      the chart reads;
#   5. git with the pod's environment and the image's helper: Dev's token read from the forge
#      Secret's read-only volume (the runtime's and the console's, group-readable by the pod's
#      fsGroup only), not from ORCA_GITEA_TOKEN, which Orca removes from its terminals; for the
#      forge's Service only, never stored by another credential helper; no password but a warning
#      when the file is missing or malformed; the forge's external address rewritten to the Service;
#   6. the backup: K8up's annotations name a container that mounts the script, the Schedule selects
#      the pod; the script, run on a home: a tar of it without the caches, a file changed while
#      read is not a failure, any other tar error is.
#
# Requires: helm, yq (v4), kubeconform, kyverno, shellcheck, python3, git, GNU tar. Needs network
# access to the CRD schema catalog.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
app() { yq ".applications.dev$1" "$root/apps/values.yaml"; }
# shellcheck source=test/lib/kubeconform-args.sh
source "$root/test/lib/kubeconform-args.sh"

chart="$root/charts/dev"
ns="$(app .namespace)"
defaults=(--values "$root/values/dev/values.yaml")
instance=(--values "$root/test/bootstrap/values/dev.yaml")
render() { # FILE ARGS...: charts/dev with the factory's defaults, then ARGS
  local file=$1; shift
  helm template dev "$chart" --namespace "$ns" "${defaults[@]}" "$@" > "$out/$file"
}
refused() { # WHAT ARGS...: the render must fail
  local what=$1; shift
  if helm template dev "$chart" --namespace "$ns" "${defaults[@]}" "$@" > /dev/null 2>&1; then
    fail "charts/dev renders $what"
  fi
  echo "    refused: $what"
}
pod() { yq "select(.kind == \"Deployment\") | .spec.template.spec$1" "$out/$2"; }
container() { pod ".containers[] | select(.name == \"$1\")$2" "$3"; }
env_of() { container "$1" ".env[] | select(.name == \"$2\") | .value" "$3"; }

echo "==> 1. The dev Application"
[[ "$(app .enabled)" == "false" ]] || fail "applications.dev must be off by default"
[[ "$(app .path)" == "charts/dev" ]] || fail "applications.dev must deploy charts/dev"
[[ "$(app '.namespaceLabels."pod-security.kubernetes.io/enforce"')" == "restricted" ]] \
  || fail "the namespace $ns must enforce Pod Security restricted"
[[ "$(app '.pruneOnDisable // false')" == "false" ]] \
  || fail "applications.dev must keep its resources when turned off: its home volume holds Dev's work"
(( $(app .syncWave) > $(yq '.applications.forgejo.syncWave' "$root/apps/values.yaml") )) \
  || fail "dev must sync after the forge it works on"
[[ "$(app .externalSecrets)" == "true" && "$(app .backup)" == "false" ]] \
  || fail "applications.dev: externalSecrets on, backup off by default"
helm template root "$root/apps" --namespace argocd > "$out/apps.yaml"
if yq -e 'select(.kind == "Application" and .metadata.name == "dev")' "$out/apps.yaml" > /dev/null 2>&1; then
  fail "the dev Application is rendered while it is off"
fi
helm template root "$root/apps" --namespace argocd --set infra.enabled=true --set externalSecrets.enabled=true \
  --set applications.dev.enabled=true --set applications.k8up.enabled=true --set applications.dev.backup=true \
  > "$out/apps-on.yaml"
dev_app() { yq "select(.kind == \"Application\" and .metadata.name == \"dev\") | $1" "$out/apps-on.yaml"; }
[[ "$(dev_app '.spec.destination.namespace')" == "$ns" ]] || fail "the dev Application does not deploy to $ns"
[[ "$(dev_app '.metadata.finalizers // [] | length')" == "0" ]] || fail "the dev Application has a resources finalizer"
[[ "$(dev_app '.spec.sources[0].path')" == "charts/dev" ]] || fail "the dev Application's first source is not charts/dev"
# shellcheck disable=SC2016 # the value files are literal
[[ "$(dev_app '.spec.sources[0].helm.valueFiles | join(" ")')" \
  == '$factory/values/dev/values.yaml $factory/values/dev/backup.yaml $infra/values/dev/values.yaml' ]] \
  || fail "the dev Application's value files: $(dev_app '.spec.sources[0].helm.valueFiles | join(" ")')"
dev_app '.spec.sources[] | select(.path == "charts/component-secrets")' | grep -q . \
  || fail "the dev Application has no ExternalSecrets with External Secrets on"
[[ "$(dev_app '.spec.sources[] | select(.path == "charts/backup") | .helm.parameters[] | select(.name == "service") | .value')" == dev ]] \
  || fail "the dev Application has no charts/backup source for itself with its backup on"
kubeconform_check "$out/apps.yaml" "$out/apps-on.yaml"

echo "==> 2. charts/dev"
helm lint --strict "$chart" "${defaults[@]}" "${instance[@]}" > /dev/null
refused "without the runtime's image" --set runtime.pairingAddress=orca.example.com \
  --set images.preview.repository=r.example.com/p --set images.preview.tag=1
refused "without the preview's image" "${instance[@]}" --set images.preview.repository=
refused "an image tagged latest" "${instance[@]}" --set images.runtime.tag=latest
refused "without a pairing address" "${instance[@]}" --set runtime.pairingAddress=
refused "a NodePort pairing Service without its node port" "${instance[@]}" --set pairingService.enabled=true \
  --set pairingService.type=NodePort
# The AppImage image's values: refused, not silently ignored (docs/dev.md#migration-to-the-orca-server-image).
refused "a runtime Ingress (no browser client)" "${instance[@]}" --set ingress.enabled=true --set ingress.hosts.runtime=orca.example.com
refused "a public address (no browser client)" "${instance[@]}" --set runtime.publicAddress=https://orca.example.com
refused "shmSize (no Chromium)" "${instance[@]}" --set shmSize=1Gi
for address in orca.example.com:x orca.example.com:99999 "[2001:db8::10]:x" "[2001:db8::10" orca.example.com/ 0.0.0.0 "::"; do
  refused "the pairing address $address" "${instance[@]}" --set-string "runtime.pairingAddress=$address"
done
render default.yaml "${instance[@]}"
render backup.yaml "${instance[@]}" --values "$root/values/dev/backup.yaml" --set 'homeBackup.excludes[0]=./.cache' \
  --set 'homeBackup.excludes[1]=node_modules' --set 'homeBackup.excludes[2]=./scratch'

render full.yaml "${instance[@]}" --set ingress.enabled=true \
  --set ingress.hosts.console=orca-console.example.com --set ingress.hosts.preview=orca-preview.example.com \
  --set pairingService.enabled=true --set pairingService.port=16768 --set forge.externalURL=https://forge.example.com/ \
  --set images.console.repository=r.example.com/console --set images.console.tag=2 \
  --set images.runtime.digest=sha256:0000000000000000000000000000000000000000000000000000000000000000 \
  --set 'imagePullSecrets[0].name=forge-registry'
render nodeport.yaml "${instance[@]}" --set pairingService.enabled=true --set pairingService.type=NodePort \
  --set pairingService.nodePort=30768
render minimal.yaml "${instance[@]}" --set console.enabled=false --set preview.enabled=false --set forge.enabled=false \
  --set ingress.enabled=true --set ingress.hosts.console=orca-console.example.com --set ingress.hosts.preview=orca-preview.example.com
kubeconform_check "$out"/default.yaml "$out"/backup.yaml "$out"/full.yaml "$out"/nodeport.yaml "$out"/minimal.yaml
python3 "$root/test/lib/pod_rules.py" --self-test
for file in default backup full nodeport minimal; do yq -o=json -I=0 '.' "$out/$file.yaml"; done > "$out/all.json"
python3 "$root/test/lib/pod_rules.py" "$out/all.json" || fail "a pod template breaks a rule of the Kubernetes API"

kinds="$(yq -N '.kind' "$out/default.yaml" | sort | xargs)"
[[ "$kinds" == "ConfigMap Deployment PersistentVolumeClaim Service" ]] || fail "default render: $kinds"
[[ "$(pod '.containers[].name' default.yaml | xargs)" == "runtime console preview" ]] \
  || fail "the pod's containers: $(pod '.containers[].name' default.yaml | xargs)"
[[ "$(container runtime .image default.yaml)" == registry.example.com/example-org/orca:0.0.0 \
  && "$(container console .image default.yaml)" == registry.example.com/example-org/orca:0.0.0 \
  && "$(container preview .image default.yaml)" == registry.example.com/example-org/orca-preview:0.0.0 ]] \
  || fail "the images: the console must default to the runtime's"
[[ "$(container console .image full.yaml)" == r.example.com/console:2 \
  && "$(container runtime .image full.yaml)" == "registry.example.com/example-org/orca:0.0.0@sha256:$(printf '0%.0s' {1..64})" ]] \
  || fail "the images set by the instance: $(container console .image full.yaml), $(container runtime .image full.yaml)"
[[ "$(pod '.imagePullSecrets[0].name' full.yaml)" == forge-registry ]] || fail "imagePullSecrets is not applied"
# The home: one claim, kept when the release goes, mounted at the image's home in the runtime and
# the console, and the HOME of both.
[[ "$(yq 'select(.kind == "PersistentVolumeClaim") | .metadata.annotations."helm.sh/resource-policy"' "$out/default.yaml")" == keep ]] \
  || fail "the home's claim is not kept when the release is deleted"
# Argo CD deploys through `helm template`: it reads its own annotation, not Helm's.
[[ "$(yq 'select(.kind == "PersistentVolumeClaim") | .metadata.annotations."argocd.argoproj.io/sync-options"' "$out/default.yaml")" == Prune=false,Delete=false ]] \
  || fail "Argo CD may prune or delete the home's claim"
claim="$(yq 'select(.kind == "PersistentVolumeClaim") | .metadata.name' "$out/default.yaml")"
[[ "$(pod ".volumes[] | select(.persistentVolumeClaim.claimName == \"$claim\") | .name" default.yaml)" == home ]] \
  || fail "the pod does not mount the home's claim"
home="$(yq '.home.path' "$chart/values.yaml")"
for c in runtime console; do
  [[ "$(container $c '.volumeMounts[] | select(.name == "home") | .mountPath' default.yaml)" == "$home" \
    && "$(env_of $c HOME default.yaml)" == "$home" ]] || fail "$c does not run in the home volume at $home"
done
[[ "$(pod '.automountServiceAccountToken' default.yaml)" == false ]] || fail "the pod mounts a Kubernetes token"
[[ "$(yq 'select(.kind == "Deployment") | .spec.strategy.type' "$out/default.yaml")" == Recreate ]] \
  || fail "two pods would share the ReadWriteOnce home during a rollout"
[[ -n "$(container runtime '.resources.requests.memory' default.yaml)" && -n "$(container runtime '.resources.limits.memory' default.yaml)" ]] \
  || fail "the runtime has no memory request and limit"
# Ingresses: none by default, one per host set, each with its TLS Secret, to its own port.
[[ -z "$(yq -N 'select(.kind == "Ingress") | .metadata.name' "$out/default.yaml")" ]] || fail "an Ingress is rendered by default"
for part in console preview; do
  ing="$(yq -N "select(.kind == \"Ingress\" and .metadata.name == \"dev-$part\")" "$out/full.yaml")"
  [[ -n "$ing" ]] || fail "no Ingress for the $part"
  [[ "$(yq '.spec.rules[0].http.paths[0].backend.service.port.name' <<<"$ing")" == "$part" \
    && "$(yq '.spec.tls[0].secretName' <<<"$ing")" == "dev-$part-tls" \
    && "$(yq '.metadata.annotations."cert-manager.io/cluster-issuer"' <<<"$ing")" == letsencrypt-prod ]] \
    || fail "the $part's Ingress: its port, TLS Secret or certificate"
  yq -e ".spec.ports[] | select(.name == \"$part\")" <<<"$(yq -N 'select(.kind == "Service" and .metadata.name == "dev")' "$out/full.yaml")" > /dev/null \
    || fail "the Service has no port $part"
done
# No browser client: no Ingress for the runtime, whatever is set.
[[ "$(yq -N 'select(.kind == "Ingress") | .metadata.name' "$out/full.yaml" | xargs)" == "dev-console dev-preview" ]] \
  || fail "the Ingresses: $(yq -N 'select(.kind == "Ingress") | .metadata.name' "$out/full.yaml" | xargs)"
[[ "$(yq -N 'select(.kind == "Ingress") | .metadata.name' "$out/minimal.yaml" | xargs)" == "" ]] \
  || fail "an Ingress is rendered for a part turned off"
[[ "$(pod '.containers[].name' minimal.yaml | xargs)" == runtime ]] || fail "the console or the preview runs while turned off"
# No public address, no shared memory, no Chromium setting: Orca Server has no browser client and
# runs no Chromium.
for file in default full nodeport minimal; do
  for c in $(pod '.containers[].name' $file.yaml); do
    [[ -z "$(container "$c" '.env[] | select(.name == "ORCA_PUBLIC_ADDRESS" or .name == "ORCA_NO_SANDBOX") | .name' $file.yaml)" ]] \
      || fail "the $c of $file.yaml has a public address or a Chromium setting"
    [[ -z "$(container "$c" '.volumeMounts[] | select(.mountPath == "/dev/shm") | .name' $file.yaml)" ]] \
      || fail "the $c of $file.yaml mounts /dev/shm"
  done
  [[ -z "$(pod '.volumes[] | select(.emptyDir.medium == "Memory") | .name' $file.yaml)" ]] \
    || fail "the pod of $file.yaml has a shared memory volume (shmSize)"
done
# The native clients' port is the pairing Service's.
[[ "$(env_of runtime ORCA_PAIRING_ADDRESS default.yaml)" == orca.example.com:6768 \
  && "$(env_of console ORCA_PAIRING_ADDRESS default.yaml)" == orca.example.com:6768 ]] || fail "the pairing address"
[[ "$(env_of runtime ORCA_HOST_PORT default.yaml)" == 6768 && "$(env_of runtime ORCA_HOST_PORT full.yaml)" == 16768 ]] \
  || fail "the pairing port must be the pairing Service's"
pairing="$(yq -N 'select(.kind == "Service" and .metadata.name == "dev-pairing")' "$out/full.yaml")"
[[ "$(yq '.spec.type' <<<"$pairing")" == LoadBalancer && "$(yq '.spec.ports | length' <<<"$pairing")" == 1 \
  && "$(yq '.spec.ports[0].targetPort' <<<"$pairing")" == runtime ]] || fail "the pairing Service must expose the runtime only"
[[ -z "$(yq -N 'select(.metadata.name == "dev-pairing") | .kind' "$out/default.yaml")" ]] || fail "a pairing Service is rendered by default"
# A NodePort is dialled on its node port.
[[ "$(env_of runtime ORCA_HOST_PORT nodeport.yaml)" == 30768 \
  && "$(yq 'select(.metadata.name == "dev-pairing") | .spec.ports[0].nodePort' "$out/nodeport.yaml")" == 30768 ]] \
  || fail "the pairing port of a NodePort Service must be its node port"
# The pairing address the native clients dial: the runtime and the console get the same, the node
# port added once, only to an address without a port that is not a URL; an IPv6 address bracketed.
for case in "orca.example.com orca.example.com:30768" "orca.example.com:30768 orca.example.com:30768" \
  "orca.example.com:40000 orca.example.com:40000" "ws://orca.example.com:30768 ws://orca.example.com:30768" \
  "2001:db8::10 [2001:db8::10]:30768" "[2001:db8::10] [2001:db8::10]:30768" \
  "[2001:db8::10]:30768 [2001:db8::10]:30768"; do
  given="${case% *}" want="${case#* }"
  render pairing.yaml "${instance[@]}" --set pairingService.enabled=true --set pairingService.type=NodePort \
    --set pairingService.nodePort=30768 --set-string "runtime.pairingAddress=$given"
  for c in runtime console; do
    [[ "$(env_of $c ORCA_PAIRING_ADDRESS pairing.yaml)" == "$want" ]] \
      || fail "the $c's pairing address for $given: $(env_of $c ORCA_PAIRING_ADDRESS pairing.yaml), not $want"
  done
done
[[ "$(env_of console ORCA_PAIRING_ADDRESS nodeport.yaml)" == orca.example.com:30768 ]] \
  || fail "the console's pairing address does not carry the node port"
# The agents' own automatic updates are off, for the runtime and the console that installs them;
# not DISABLE_UPDATES, which would block Claude Code's installer (docs/orca-server-image.md).
for c in runtime console; do
  [[ "$(env_of $c DISABLE_AUTOUPDATER default.yaml)" == 1 && "$(env_of $c OPENCODE_DISABLE_AUTOUPDATE default.yaml)" == 1 ]] \
    || fail "the $c's agents may update themselves: DISABLE_AUTOUPDATER and OPENCODE_DISABLE_AUTOUPDATE must be 1"
  [[ -z "$(container $c '.env[] | select(.name == "DISABLE_UPDATES") | .name' default.yaml)" ]] \
    || fail "the chart sets DISABLE_UPDATES for the $c: it blocks Claude Code's installer"
done
# The console reads its Access settings at its start only: the pod waits for them.
[[ "$(container console '.env[] | select(.valueFrom.secretKeyRef) | .valueFrom.secretKeyRef.optional // false' default.yaml | sort -u | xargs)" == false ]] \
  || fail "the console starts without its Cloudflare Access settings"
# The forge, through its Service.
forge_api="$(env_of runtime ORCA_GITEA_API_BASE_URL default.yaml)"
[[ "$forge_api" == "$(yq '.forge.url' "$chart/values.yaml")/api/v1" && "$forge_api" == http://forgejo-http.forgejo.svc.* ]] \
  || fail "Orca's forge API is not the forge's Service: $forge_api"
[[ -z "$(env_of runtime ORCA_GITEA_API_BASE_URL minimal.yaml)" ]] || fail "the forge's settings with forge.enabled off"

echo "==> 3. Pod Security restricted"
# The pod of each render, under its own name (Kyverno refuses two resources of the same name).
for file in default backup full nodeport minimal; do
  FILE=$file yq 'select(.kind == "Deployment") | .metadata.name = "dev-" + strenv(FILE)' "$out/$file.yaml"
  echo ---
done > "$out/all.yaml"
kyverno apply "$root/test/dev/policies.yaml" --resource "$out/all.yaml" --remove-color > "$out/kyverno.txt" 2>&1 \
  || { cat "$out/kyverno.txt" >&2; fail "Dev's pod breaks Pod Security restricted"; }
summary="$(grep -E '^pass: [0-9]+, fail: [0-9]+' "$out/kyverno.txt" | tail -1)"
echo "    $summary"
[[ "$summary" =~ ^pass:\ [1-9][0-9]*,\ fail:\ 0,.*error:\ 0, ]] || { cat "$out/kyverno.txt" >&2; fail "policy failures or errors"; }
yq 'select(.kind == "Deployment") | (.spec.template.spec.containers[] | select(.name == "runtime") | .securityContext.capabilities.add) = ["SYS_ADMIN"]' \
  "$out/default.yaml" > "$out/bad.yaml"
if kyverno apply "$root/test/dev/policies.yaml" --resource "$out/bad.yaml" --remove-color > "$out/bad.txt" 2>&1 \
  && grep -qE '^pass: [0-9]+, fail: 0,' "$out/bad.txt"; then
  fail "the policy accepts a container with SYS_ADMIN"
fi

echo "==> 4. The Secrets"
helm lint --strict "$root/charts/component-secrets" --values "$root/values/dev/external-secrets.yaml" > /dev/null
helm template dev-secrets "$root/charts/component-secrets" --namespace "$ns" \
  --values "$root/values/dev/external-secrets.yaml" > "$out/secrets.yaml"
kubeconform_check "$out/secrets.yaml"
# Every Secret key the pod reads comes from an ExternalSecret.
while read -r ref; do
  name="${ref% *}" key="${ref#* }"
  yq -e "select(.kind == \"ExternalSecret\" and .spec.target.name == \"$name\") | .spec.data[] | select(.secretKey == \"$key\")" \
    "$out/secrets.yaml" > /dev/null || fail "the pod reads $name/$key, which no ExternalSecret writes"
done < <(yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[].env[] | select(.valueFrom.secretKeyRef) | .valueFrom.secretKeyRef.name + " " + .valueFrom.secretKeyRef.key' "$out/full.yaml" | sort -u)
[[ "$(yq 'select(.spec.target.name == "dev-forge") | .spec.data[0].remoteRef.key' "$out/secrets.yaml")" == FORGE_DEV_TOKEN ]] \
  || fail "Dev's forge token is not FORGE_DEV_TOKEN, the key technocomplex forge-accounts writes"

echo "==> 5. git with the pod's environment"
# The forge's Secret: mounted read-only by the runtime and the console, group-readable by the pod's
# fsGroup (the runtime's user) only, the key `token` at <mount>/token.
forge_secret="$(yq '.forge.tokenSecret' "$chart/values.yaml")"
[[ "$(pod '.volumes[] | select(.name == "forge-token") | .secret.secretName' full.yaml)" == "$forge_secret" \
  && "$(pod '.volumes[] | select(.name == "forge-token") | .secret.items | map(.key + "=" + .path) | join(" ")' full.yaml)" == token=token ]] \
  || fail "the pod does not mount the key token of the Secret $forge_secret"
mode="$(pod '.volumes[] | select(.name == "forge-token") | .secret.defaultMode' full.yaml)"
(( mode == 8#440 )) || fail "the forge token's mode is $mode, not 0440"
[[ "$(pod '.securityContext.fsGroup' full.yaml)" == "$(pod '.securityContext.runAsUser' full.yaml)" ]] \
  || fail "the forge token's group (fsGroup) is not the runtime's user's"
token_mount="$(container runtime '.volumeMounts[] | select(.name == "forge-token") | .mountPath' full.yaml)"
for c in runtime console; do
  [[ "$(container $c '.volumeMounts[] | select(.name == "forge-token") | .mountPath + " " + (.readOnly | tostring)' full.yaml)" == "$token_mount true" ]] \
    || fail "the $c does not mount the forge token read-only at $token_mount"
done
[[ -z "$(pod '.volumes[] | select(.name == "forge-token") | .name' minimal.yaml)" ]] || fail "the forge token is mounted with forge.enabled off"
# The helper the chart names is the image's.
helper_bin=/usr/local/bin/orca-forge-file-credential
grep -qx "COPY images/orca/docker/orca-forge-file-credential $helper_bin" "$root/images/orca/Dockerfile" \
  || fail "the image does not install $helper_bin"
# git as in a terminal of Orca: no ORCA_GITEA_TOKEN, the Secret's file instead (the image's helper
# and the mount taken from the repository and a directory of the test).
mkdir -p "$out/home" "$out/forge-token"
printf 'dev-token\n' > "$out/forge-token/token"  # as External Secrets writes it, a newline or not
git_env=(env -i PATH="$PATH" HOME="$out/home" GIT_TERMINAL_PROMPT=0)
while IFS=$'\t' read -r name value; do
  value="${value//$helper_bin/$root/images/orca/docker/orca-forge-file-credential}"
  git_env+=("$name=${value//$token_mount\//$out/forge-token/}")
done < <(yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "runtime") | .env[] | select(.name | test("^GIT_CONFIG_")) | .name + "\t" + .value' "$out/full.yaml")
[[ " ${git_env[*]} " == *" GIT_CONFIG_VALUE_2=$root/images/orca/docker/orca-forge-file-credential $out/forge-token/token "* ]] \
  || fail "git's helper for the forge is not $helper_bin $token_mount/token"
# A login that stores credentials, as `git config --global credential.helper store` would.
"${git_env[@]}" git config --global credential.helper store
forge_url="$(yq '.forge.url' "$chart/values.yaml")"
forge_host="${forge_url#http://}"
filled="$(printf 'protocol=http\nhost=%s\n\n' "$forge_host" | "${git_env[@]}" git credential fill)"
{ grep -qx 'username=dev' <<<"$filled" && grep -qx 'password=dev-token' <<<"$filled"; } \
  || fail "git does not give Dev's token to the forge's Service: $filled"
printf 'protocol=http\nhost=%s\nusername=dev\npassword=dev-token\n\n' "$forge_host" | "${git_env[@]}" git credential approve
[[ ! -s "$out/home/.git-credentials" ]] || fail "another credential helper stored Dev's token"
other="$(printf 'protocol=https\nhost=elsewhere.example.com\n\n' | "${git_env[@]}" git credential fill 2>&1 || true)"
! grep -q dev-token <<<"$other" || fail "git gives Dev's token to another host"
[[ "$("${git_env[@]}" git ls-remote --get-url https://forge.example.com/org/repo.git)" == "$forge_url/org/repo.git" ]] \
  || fail "the forge's external address is not rewritten to its Service"
# No Secret, an empty token or one with another line: no password (git asks nobody, with no
# terminal), a warning that never shows the token.
for bad in missing empty injected; do
  case $bad in
    missing) rm -f "$out/forge-token/token" ;;
    empty) : > "$out/forge-token/token" ;;
    injected) printf 'dev-token\nusername=other\n' > "$out/forge-token/token" ;;
  esac
  rc=0; filled="$(printf 'protocol=http\nhost=%s\n\n' "$forge_host" | "${git_env[@]}" git credential fill 2>&1)" || rc=$?
  [[ "$rc" != 0 && "$filled" != *password=* && "$filled" != *dev-token* && "$filled" == *orca-forge-file-credential:* ]] \
    || fail "git's answer with a $bad forge token (exit $rc): $filled"
done
shellcheck -s sh "$root/images/orca/docker/orca-forge-file-credential" || fail "the forge's credential helper breaks shellcheck"

echo "==> 6. The backup"
# K8up runs the command in the container it names, which mounts the script; the Schedule selects the pod.
command="$(yq 'select(.kind == "Deployment") | .spec.template.metadata.annotations."k8up.io/backupcommand"' "$out/backup.yaml")"
target="$(yq 'select(.kind == "Deployment") | .spec.template.metadata.annotations."k8up.io/backupcommand-container"' "$out/backup.yaml")"
script="${command##* }"
[[ "$command" == "/bin/sh $script" ]] || fail "the backup command: $command"
mount="$(container "$target" '.volumeMounts[] | select(.name == "backup-script") | .mountPath' backup.yaml)"
[[ -n "$mount" && "$script" == "$mount/$(yq 'select(.kind == "ConfigMap") | .data | keys | .[0]' "$out/backup.yaml")" ]] \
  || fail "the container $target does not mount the backup script $script"
[[ "$(yq 'select(.kind == "Deployment") | .spec.template.metadata.annotations."k8up.io/backupcommand"' "$out/default.yaml")" == null ]] \
  || fail "the backup command is set without the backup declaration"
helm template dev-backup "$root/charts/backup" --namespace "$ns" "${defaults[@]}" --values "$root/values/dev/backup.yaml" \
  --set service=dev --set externalSecret=true > "$out/backup-chart.yaml"  # validated by test/bootstrap/render.sh
selector="$(yq -o json -I0 'select(.kind == "Schedule") | .spec.backup.labelSelectors[0].matchLabels' "$out/backup-chart.yaml")"
labels="$(yq -o json -I0 'select(.kind == "Deployment") | .spec.template.metadata.labels' "$out/backup.yaml")"
python3 -c 'import json, sys; s, p = json.loads(sys.argv[1]), json.loads(sys.argv[2]); sys.exit(0 if s and all(p.get(k) == v for k, v in s.items()) else 1)' \
  "$selector" "$labels" || fail "the Schedule ($selector) does not select Dev's pod ($labels)"
# The script, on a home.
yq 'select(.kind == "ConfigMap") | .data."home-tar.sh"' "$out/backup.yaml" > "$out/home-tar.sh"
# A Helm template in the chart: checked as rendered.
shellcheck -s sh "$out/home-tar.sh" || fail "the rendered backup script breaks shellcheck"
h="$out/orca-home"
mkdir -p "$h/projects/app/.git" "$h/projects/app/node_modules/x" "$h/.cache/big" "$h/.ssh" "$h/projects/app/target" "$h/scratch"
echo tmp > "$h/scratch/file"  # an instance's own exclude (homeBackup.excludes)
echo code > "$h/projects/app/main.rs"; echo key > "$h/.ssh/id_ed25519"; chmod 600 "$h/.ssh/id_ed25519"
echo dep > "$h/projects/app/node_modules/x/index.js"; echo cached > "$h/.cache/big/blob"
printf 'Signature: 8a477f597d28d172789f06886806bc55\n' > "$h/projects/app/target/CACHEDIR.TAG"; echo obj > "$h/projects/app/target/out"
HOME="$h" sh "$out/home-tar.sh" > "$out/home.tar" || fail "the backup script failed on a home"
listing="$(tar -tf "$out/home.tar" | sort | xargs)"
for want in ./projects/app/main.rs ./.ssh/id_ed25519; do [[ " $listing " == *" $want "* ]] || fail "the backup lacks $want: $listing"; done
# A file it cannot read fails the backup (a root user reads every file: then the option is checked).
grep -q -- '--ignore-failed-read' "$out/home-tar.sh" && fail "the backup script succeeds on files it cannot read"
if [[ "$(id -u)" != 0 ]]; then
  echo secret > "$h/unreadable"; chmod 000 "$h/unreadable"
  # To a file: GNU tar reads no file when its archive is /dev/null.
  rc=0; HOME="$h" sh "$out/home-tar.sh" > "$out/unreadable.tar" 2> /dev/null || rc=$?
  [[ "$rc" == 2 ]] || fail "the backup script exits $rc on a file it cannot read"
  rm -f "$h/unreadable"
fi
for skip in node_modules/x/index.js .cache/big/blob target/out scratch/file; do [[ " $listing " != *"$skip "* ]] || fail "the backup holds the cache $skip"; done
# tar's exit status: 1 (a file changed while read) is a success, 2 (an unreadable file, ...) is a failure.
mkdir -p "$out/bin"
for status in 1 2; do
  printf '#!/bin/sh\ncat > /dev/null </dev/null\nexit %s\n' "$status" > "$out/bin/tar"; chmod +x "$out/bin/tar"
  rc=0; HOME="$h" PATH="$out/bin:$PATH" sh "$out/home-tar.sh" > /dev/null || rc=$?
  [[ "$rc" == $(( status == 1 ? 0 : status )) ]] || fail "tar exiting $status makes the backup script exit $rc"
done
rc=0; HOME="$out/missing" sh "$out/home-tar.sh" > /dev/null 2>&1 || rc=$?
[[ "$rc" != 0 ]] || fail "the backup script succeeds without a home"

echo "OK: Dev's package"
