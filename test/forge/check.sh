#!/usr/bin/env bash
# Checks of the forge package (docs/forge.md#tests), run on pull requests:
#   1. renders every Application of the forge, as with the forge turned on;
#   2. validates the manifests against the Kubernetes API: schemas with kubeconform (strict),
#      then the rules schemas do not carry (unique container, volume and port names in a pod,
#      volume mounts that resolve), which the API server enforces and Argo CD reports at sync;
#   3. applies the forge's policies (no privileged pod but the runner's Docker-in-Docker sidecar,
#      Pod Security level of each namespace) with the Kyverno CLI, and checks that they refuse a
#      privileged pod elsewhere and any other privileged container in the runner's namespace;
#   4. checks that pinned versions agree (tools image, Forgejo image of the sidecar);
#   5. lints the scripts, tests the restore layout on a synthetic dump, forge-config's branch
#      protection globs and Dev's prefixes against the commitlint preset, the warm runners' janitor,
#      the CI's path filter (scripts/ci/changed.sh) and the copy of Forgejo's volume
#      (scripts/forge/forge-volume.sh) with a stub of kubectl;
#   6. generates BuildKit certificates and checks them.
# The permission tests of the accounts (test/forge/accounts.sh) need Docker and run apart.
#
# Requires: helm, yq (v4), kubeconform, kyverno, shellcheck, python3 (>= 3.12), openssl, tar,
# sha256sum. Needs network access to the chart repositories and to the CRD schema catalog.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT

forge_apps=(forgejo buildkit forgejo-runner forge-config renovate)
# As on a cluster with the `keda` Application on: the runner's default mode (auto) is then keda.
keda_api=(--api-versions keda.sh/v1alpha1/ScaledJob --api-versions keda.sh/v1alpha1/ScaledObject
  --api-versions keda.sh/v1alpha1/TriggerAuthentication)
fail() { echo "FAIL: $*" >&2; exit 1; }
# What an instance sets for the runner (docs/forge.md, Turn it on in an instance, step 5).
runner_instance=(--set registry.host=forge.example.com)

echo "==> Render the forge's Applications"
for name in "${forge_apps[@]}"; do
  app="$(yq ".applications.\"$name\"" "$root/apps/values.yaml")"
  [[ "$app" != "null" ]] || fail "applications.$name is missing from apps/values.yaml"
  [[ "$(yq '.enabled' <<<"$app")" == "false" ]] || fail "applications.$name must be off by default"
  namespace="$(yq '.namespace' <<<"$app")"
  release="$(yq ".releaseName // \"$name\"" <<<"$app")"
  values=()
  [[ -f "$root/values/$name/values.yaml" ]] && values+=(--values "$root/values/$name/values.yaml")
  # The instance's value the runner requires: the forge's domain, its registry.
  [[ "$name" != forgejo-runner ]] || values+=("${runner_instance[@]}")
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
# The runner in its default mode, KEDA: warm runners for the checks, a StatefulSet that KEDA scales
# from 0 to warm.maxRunners, and fresh pods for `freshLabels`, one Job per waiting job, at most
# fresh.maxJobs at once. The fresh pod is checked as a Job too (KEDA's jobTargetRef is a Job's spec)
# by the API rules and the policies below.
runner="$out/forgejo-runner.yaml"
runner_values="$root/charts/forgejo-runner/values.yaml"
for kind in StatefulSet/forgejo-runner-warm ScaledObject/forgejo-runner-warm ScaledJob/forgejo-runner-fresh \
  ResourceQuota/forgejo-runner ConfigMap/forgejo-runner ConfigMap/forgejo-runner-fresh; do
  yq -e "select(.kind == \"${kind%/*}\" and .metadata.name == \"${kind#*/}\")" "$runner" > /dev/null \
    || fail "the runner renders no $kind in its default mode with KEDA in the cluster"
done
yq -e 'select(.kind == "CronJob")' "$runner" > /dev/null 2>&1 \
  && fail "the runner renders a CronJob next to its KEDA resources"
for kind in ScaledJob ScaledObject; do
  [[ "$(yq "select(.kind == \"$kind\") | .spec.minReplicaCount" "$runner")" == "0" ]] \
    || fail "the runner's $kind must have no pod while no job waits (minReplicaCount 0)"
  [[ "$(yq "select(.kind == \"$kind\") | .spec.maxReplicaCount" "$runner")" =~ ^[1-9][0-9]*$ ]] \
    || fail "the runner's $kind has no cap (maxReplicaCount)"
done
[[ "$(yq 'select(.kind == "ScaledObject") | .spec.scaleTargetRef.name' "$runner")" == "forgejo-runner-warm" ]] \
  || fail "the ScaledObject does not scale the warm runners"
[[ "$(yq 'select(.kind == "ScaledJob") | .spec.rollout.strategy' "$runner")" == "gradual" ]] \
  || fail "a change of the ScaledJob must not delete the running CI jobs (rollout gradual)"
# KEDA sets the number of warm runners: Argo CD must not set it back.
[[ "$(yq 'select(.kind == "StatefulSet") | .spec | has("replicas")' "$runner")" == "false" ]] \
  || fail "the warm runners' StatefulSet sets replicas, which KEDA owns"
[[ "$(yq 'select(.kind == "StatefulSet") | .spec.persistentVolumeClaimRetentionPolicy.whenDeleted' "$runner")" == "Delete" ]] \
  || fail "the warm runners' cache volumes must be deleted with them"
# A stopped warm runner finishes its job: the chart refuses a stop timeout shorter than jobTimeout,
# and the pod's grace period and the runner's shutdown_timeout follow it.
if helm template forgejo-runner "$root/charts/forgejo-runner" "${runner_instance[@]}" "${keda_api[@]}" --set jobTimeout=1h30m \
  --set warm.stopTimeoutSeconds=5399 > /dev/null 2>&1; then
  fail "the chart accepts a warm.stopTimeoutSeconds shorter than jobTimeout"
fi
helm template forgejo-runner "$root/charts/forgejo-runner" "${runner_instance[@]}" "${keda_api[@]}" --set jobTimeout=1h30m \
  --set warm.stopTimeoutSeconds=5400 > /dev/null || fail "the chart refuses a warm.stopTimeoutSeconds equal to jobTimeout"
stop="$(yq '.warm.stopTimeoutSeconds' "$runner_values")"
(( $(yq 'select(.kind == "StatefulSet") | .spec.template.spec.terminationGracePeriodSeconds' "$runner") > stop )) \
  || fail "the warm runners' grace period is not longer than their shutdown_timeout"
yq 'select(.kind == "ConfigMap" and .metadata.name == "forgejo-runner") | .data["config.yaml"]' "$runner" \
  | grep -qx "  shutdown_timeout: ${stop}s" || fail "the warm runners' shutdown_timeout is not warm.stopTimeoutSeconds"
# The warm runners take `labels`, the fresh pods `freshLabels`, each tier its own registration.
tier_labels() { yq "select(.kind == \"ConfigMap\" and .metadata.name == \"$2\") | .data[\"config.yaml\"] | from_yaml | .runner.labels | map(sub(\":.*\", \"\")) | join(\",\")" "$1"; }
runner_labels="$(yq '[.labels[] | sub(":.*", "")] | join(",")' "$runner_values")"
fresh_labels="$(yq '[.freshLabels[] | sub(":.*", "")] | join(",")' "$runner_values")"
[[ "$(tier_labels "$runner" forgejo-runner)" == "$runner_labels" ]] || fail "the warm runners do not take labels ($runner_labels)"
[[ "$(tier_labels "$runner" forgejo-runner-fresh)" == "$fresh_labels" ]] || fail "the fresh pods do not take freshLabels ($fresh_labels)"
yq 'select(.kind == "ScaledJob") | {"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": .metadata.name + "-scaledjob", "namespace": .metadata.namespace}, "spec": .spec.jobTargetRef}' \
  "$runner" > "$out/forgejo-runner-scaledjob-pod.yaml"
[[ "$(yq '.spec.template.spec.initContainers[] | select(.name == "install-runner") | .env[] | select(.name == "RUNNER_NAME") | .value' "$out/forgejo-runner-scaledjob-pod.yaml")" \
  == "$(yq '.fresh.name' "$runner_values")" ]] || fail "the fresh pods do not register as fresh.name"
yq 'select(.kind == "StatefulSet")' "$runner" > "$out/forgejo-runner-warm.txt"
# The quota leaves room for every runner at once: warm.maxRunners warm runners, fresh.maxJobs fresh
# pods (each pod counted with all its containers, init containers included).
yq -o=json -I=0 'select(.kind == "StatefulSet" or .kind == "ScaledJob" or .kind == "ResourceQuota")' "$runner" \
  | python3 -c '
import json, sys
units = {"": 1, "m": 1e-3, "k": 1e3, "M": 1e6, "G": 1e9, "T": 1e12, "Ki": 2**10, "Mi": 2**20, "Gi": 2**30, "Ti": 2**40}
def qty(v):
    v = str(v)
    for u in sorted(units, key=len, reverse=True):
        if u and v.endswith(u):
            return float(v[: -len(u)]) * units[u]
    return float(v)
docs = [json.loads(line) for line in sys.stdin if line.strip()]
by = {d["kind"]: d for d in docs}
need = {}
def add(key, value):
    need[key] = need.get(key, 0) + value
def pod(spec, times):
    for c in spec.get("initContainers", []) + spec["containers"]:
        for kind in ("requests", "limits"):
            for res in ("cpu", "memory"):
                value = c.get("resources", {}).get(kind, {}).get(res)
                if value is None:
                    sys.exit(f"FAIL: container {c["name"]} declares no {kind}.{res}, which the quota requires")
                add(f"{kind}.{res}", qty(value) * times)
sts, job, quota = by["StatefulSet"], by["ScaledJob"], by["ResourceQuota"]["spec"]["hard"]
warm = int(sys.argv[1]); fresh = int(sys.argv[2])
pod(sts["spec"]["template"]["spec"], warm)
pod(job["spec"]["jobTargetRef"]["template"]["spec"], fresh)
for claim in sts["spec"]["volumeClaimTemplates"]:
    add("requests.storage", qty(claim["spec"]["resources"]["requests"]["storage"]) * warm)
    add("persistentvolumeclaims", warm)
for key, value in need.items():
    if key not in quota:
        sys.exit(f"FAIL: the runners quota does not bound {key}")
    if qty(quota[key]) < value:
        sys.exit(f"FAIL: the runners quota {key} ({quota[key]}) is below what its runners need at once ({value:g})")
' "$(yq '.warm.maxRunners' "$runner_values")" "$(yq '.fresh.maxJobs' "$runner_values")"
# Without KEDA in the cluster, the default mode (auto) falls back to the CronJob: one job at a time,
# in a fresh pod, for every label.
helm template forgejo-runner "$root/charts/forgejo-runner" "${runner_instance[@]}" --namespace forgejo-runner \
  | yq '(select(.metadata != null and .metadata.namespace == null) | .metadata.namespace) = "forgejo-runner"' \
  > "$out/forgejo-runner-cron-all.txt"
yq 'select(.kind == "CronJob")' "$out/forgejo-runner-cron-all.txt" > "$out/forgejo-runner-cronjob.yaml"
[[ "$(yq '.spec.concurrencyPolicy' "$out/forgejo-runner-cronjob.yaml")" == "Forbid" ]] \
  || fail "the runner's CronJob must run one job at a time"
[[ "$(tier_labels "$out/forgejo-runner-cron-all.txt" forgejo-runner)" == "$runner_labels,$fresh_labels" ]] \
  || fail "the CronJob does not take every label ($runner_labels,$fresh_labels)"
for template in "$out/forgejo-runner-scaledjob-pod.yaml:.spec.template" "$out/forgejo-runner-cronjob.yaml:.spec.jobTemplate.spec.template" \
  "$out/forgejo-runner-warm.txt:.spec.template"; do
  [[ "$(yq "${template#*:}.spec.initContainers[] | select(.name == \"dind\") | .restartPolicy" "${template%%:*}")" == "Always" ]] \
    || fail "the runner's Docker daemon must be a native sidecar (init container dind, restartPolicy Always), in ${template%%:*}"
done
# Forgejo registers both runners with the labels they take, the fresh one with the secret the
# fresh pods derive, by the same command.
register() { yq ".extraContainers[] | select(.name == \"register-runner\") | .env[] | select(.name == \"$1\") | .value" "$root/values/forgejo/values.yaml"; }
[[ "$runner_labels" == "$(register RUNNER_LABELS)" ]] \
  || fail "Forgejo registers the runner with labels $(register RUNNER_LABELS), the runner has $runner_labels"
[[ "$fresh_labels" == "$(register RUNNER_FRESH_LABELS)" ]] \
  || fail "Forgejo registers the fresh runner with labels $(register RUNNER_FRESH_LABELS), the fresh pods have $fresh_labels"
[[ "$(yq '.fresh.name' "$runner_values")" == "$(register RUNNER_FRESH_NAME)" ]] \
  || fail "Forgejo registers the fresh runner as $(register RUNNER_FRESH_NAME), not fresh.name"
# Each registration secret is the same one-way hash of the shared secret on both sides.
init_script() { yq "$2.spec.initContainers[] | select(.name == \"install-runner\") | .command[2]" "$1"; }
for check in "warm:main:$out/forgejo-runner-warm.txt:.spec.template" "fresh:fresh:$out/forgejo-runner-scaledjob-pod.yaml:.spec.template" \
  "cron:main:$out/forgejo-runner-cronjob.yaml:.spec.jobTemplate.spec.template"; do
  IFS=: read -r tier role file path <<<"$check"
  init_script "$file" "$path" | grep -qxF "secret=\"\$(printf '$role:%s' \"\$shared\" | sha1sum | cut -c1-40)\"" \
    || fail "the $tier pods do not derive their registration secret as the $role runner's"
done
for role in main fresh; do
  yq '.extraContainers[] | select(.name == "register-runner") | .command[2]' "$root/values/forgejo/values.yaml" \
    | grep -qF "_secret=\"\$(printf '$role:%s' \"\$RUNNER_SECRET\" | sha1sum | cut -c1-40)\"" \
    || fail "Forgejo does not derive the $role runner's secret as its pods do"
done
[[ "$(yq '.applications."forgejo-runner".namespaceLabels."pod-security.kubernetes.io/enforce"' "$root/apps/values.yaml")" == "privileged" ]] \
  || fail "the namespace forgejo-runner must be labelled privileged for the Docker-in-Docker sidecar"
# The tools image comes from the forge's registry by default (docs/forge.md#the-tools-image), with
# the pull Secret, on every runner pod; a fresh pod runs the Docker image instead, so that it
# starts before the registry has a tools image. An instance may still set its own repository, and
# the chart refuses to render without the forge's domain.
pod_image() { yq "$2.spec.containers[] | select(.name == \"runner\") | .image" "$1"; }
tools_ref="forge.example.com/factory/forge-runner:$(yq '.toolsImage.tag' "$runner_values")"
dind_ref="$(yq '.dind.image.repository + ":" + .dind.image.tag' "$runner_values")"
[[ "$(pod_image "$out/forgejo-runner-warm.txt" .spec.template)" == "$tools_ref" ]] \
  || fail "the warm runners do not run $tools_ref from the forge's registry"
[[ "$(pod_image "$out/forgejo-runner-cronjob.yaml" .spec.jobTemplate.spec.template)" == "$tools_ref" ]] \
  || fail "the CronJob's pods do not run $tools_ref from the forge's registry"
[[ "$(pod_image "$out/forgejo-runner-scaledjob-pod.yaml" .spec.template)" == "$dind_ref" ]] \
  || fail "the fresh pods' runner does not run the Docker image ($dind_ref)"
for template in "$out/forgejo-runner-scaledjob-pod.yaml:.spec.template" "$out/forgejo-runner-cronjob.yaml:.spec.jobTemplate.spec.template" \
  "$out/forgejo-runner-warm.txt:.spec.template"; do
  [[ "$(yq "${template#*:}.spec.imagePullSecrets[].name" "${template%%:*}")" == "forgejo-registry" ]] \
    || fail "the runner pods of ${template%%:*} have no pull Secret forgejo-registry"
done
other="$(helm template forgejo-runner "$root/charts/forgejo-runner" --set toolsImage.repository=registry.example.com/tools \
  --set registry.pullSecretName= "${keda_api[@]}" | yq 'select(.kind == "StatefulSet") | .spec.template.spec')"
[[ "$(yq '.containers[] | select(.name == "runner") | .image' <<<"$other")" == "registry.example.com/tools:$(yq '.toolsImage.tag' "$runner_values")" ]] \
  || fail "an instance cannot set its own toolsImage.repository"
[[ "$(yq '.imagePullSecrets' <<<"$other")" == "null" ]] || fail "an empty registry.pullSecretName still renders a pull Secret"
if helm template forgejo-runner "$root/charts/forgejo-runner" "${keda_api[@]}" > /dev/null 2>&1; then
  fail "the runner renders without registry.host"
fi
if helm template forgejo-runner "$root/charts/forgejo-runner" "${keda_api[@]}" --set registry.host=https://forge.example.com > /dev/null 2>&1; then
  fail "the runner accepts a URL as registry.host"
fi
# The jobs' Docker daemon pushes to Forgejo's registry through its Service, in clear HTTP for that
# host only (the images workflow, #141), and keeps Docker's loopback default, which any
# --insecure-registry drops (#156); not with an https forgejo.url.
insecure_wanted=$'--insecure-registry=forgejo-http.forgejo.svc:3000\n--insecure-registry=127.0.0.0/8\n--insecure-registry=::1/128'
for template in "$out/forgejo-runner-scaledjob-pod.yaml:.spec.template" "$out/forgejo-runner-warm.txt:.spec.template"; do
  [[ "$(yq "${template#*:}.spec.initContainers[] | select(.name == \"dind\") | .command[] | select(test(\"^--insecure-registry\"))" "${template%%:*}")" \
    == "$insecure_wanted" ]] \
    || fail "the Docker daemon of ${template%%:*} does not reach Forgejo's registry through its Service, or lost the loopback"
done
https_dind="$(helm template forgejo-runner "$root/charts/forgejo-runner" "${runner_instance[@]}" "${keda_api[@]}" \
  --set forgejo.url=https://forge.example.com | yq 'select(.kind == "StatefulSet") | .spec.template.spec.initContainers[] | select(.name == "dind") | .command[]')"
! grep -q -- '--insecure-registry' <<<"$https_dind" || fail "an https forgejo.url still allows clear HTTP to the registry"
# The pull Secret: a dockerconfigjson built by External Secrets from the store's two keys.
helm template forgejo-runner-secrets "$root/charts/component-secrets" --namespace forgejo-runner \
  --values "$root/values/forgejo-runner/external-secrets.yaml" "${keda_api[@]}" > "$out/runner-secrets.yaml"
pull="$(yq 'select(.metadata.name == "forgejo-registry") | .spec' "$out/runner-secrets.yaml")"
[[ "$(yq '.target.template.type' <<<"$pull")" == "kubernetes.io/dockerconfigjson" ]] \
  || fail "the ExternalSecret forgejo-registry does not build a dockerconfigjson Secret"
[[ "$(yq '[.data[].remoteRef.key] | sort | join(",")' <<<"$pull")" == "FORGE_REGISTRY_HOST,FORGE_REGISTRY_PULL_TOKEN" ]] \
  || fail "the ExternalSecret forgejo-registry does not read FORGE_REGISTRY_HOST and FORGE_REGISTRY_PULL_TOKEN"
# What External Secrets makes of the template, with Go's template engine standing in: a valid
# dockerconfigjson whose auth is the token for the host.
auth="$(printf 'registry:placeholder' | base64)"
printf '%s' "$(yq '.target.template.data[".dockerconfigjson"]' <<<"$pull")" \
  | sed -e 's/{{ \.host }}/forge.example.com/' -e "s/{{ printf \"registry:%s\" \\.token | b64enc }}/$auth/" \
  | AUTH=$auth yq -p json -e '.auths["forge.example.com"].auth == strenv(AUTH)' > /dev/null \
  || fail "the template of forgejo-registry is not the dockerconfigjson of the forge's host"
# The registry account reads the organization's packages, nothing else.
[[ "$(yq 'select(.kind == "ConfigMap" and .metadata.name == "forge-config") | .data["config.json"] | from_json | .accounts.registry.team | .permission + " " + (.units | to_entries | map(.key + "=" + .value) | join(","))' "$out/forge-config.yaml")" \
  == "read repo.packages=read" ]] || fail "the registry account must read packages only"
yq -e 'select(.kind == "CronJob" and .metadata.name == "forge-config")' "$out/forge-config.yaml" > /dev/null \
  || fail "forge-config renders no CronJob forge-config (technocomplex creates its Jobs from it)"
yq -e 'select(.kind == "ConfigMap" and .metadata.name == "forge-config") | .data["config.json"] | from_json | .accounts.dev' \
  "$out/forge-config.yaml" > /dev/null || fail "forge-config renders no configuration with the accounts"

# Every document of every file, a file that does not start with `---` included (the .txt files are
# copies of documents already there).
yq ea 'select(. != null)' "$out"/*.yaml > "$out/all.txt"
mv "$out/all.txt" "$out/all.yaml"
# The helper pods of scripts/forge/forge-volume.sh (the copy of Forgejo's volume before an
# upgrade) are held to the same rules as the namespace's other pods.
for mode in backup restore; do
  printf -- '---\n'
  # One name per mode: both are in the same set of resources here.
  "$root/scripts/forge/forge-volume.sh" manifest "$mode" | yq ".metadata.name += \"-$mode\""
done >> "$out/all.yaml"
# The Job of scripts/forge/restore-snapshot.sh (the restore in the cluster) too: it mounts the
# volume, a scratch emptyDir, its scripts and restic's binary, and reads only the repository's Secret.
"$root/scripts/forge/restore-snapshot.sh" --manifest latest > "$out/restore-job.txt"
[[ "$(yq '[.spec.template.spec.volumes[] | (.persistentVolumeClaim.claimName // .configMap.name // (select(has("emptyDir")) | "emptyDir:" + .name))] | join(" ")' "$out/restore-job.txt")" \
  == "forgejo-data emptyDir:scratch forge-restore-scripts emptyDir:tools emptyDir:tmp" ]] \
  || fail "the restore Job mounts more than the volume, its scratch, its scripts, restic and /tmp"
[[ "$(yq '[.. | select(has("secretRef") or has("secretKeyRef") or has("secret")) ] | length' "$out/restore-job.txt")" == 1 \
  && "$(yq '.spec.template.spec.containers[0].envFrom[0].secretRef.name' "$out/restore-job.txt")" == k8up-repo ]] \
  || fail "the restore Job reads another Secret than k8up-repo"
[[ "$(yq '.spec.backoffLimit' "$out/restore-job.txt")" == 0 ]] || fail "Kubernetes must not run the restore again by itself"
# shellcheck disable=SC2016 # sed's pattern, not a shell expansion
fetch_restic="$(sed -n 's/^image=\${RESTIC_IMAGE:-\(.*\)}$/\1/p' "$root/scripts/backup/snapshot-fetch.sh")"
[[ -n "$fetch_restic" && "$(yq '.spec.template.spec.initContainers[0].image' "$out/restore-job.txt")" == "$fetch_restic" ]] \
  || fail "the restore Job and snapshot-fetch.sh run different restic images"
{ printf -- '---\n'; cat "$out/restore-job.txt"; } >> "$out/all.yaml"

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
# The warm runners' janitor runs the Docker daemon's image, as a restricted container.
yq '(.spec.template.spec.containers[] | select(.name == "janitor") | .securityContext.privileged) = true' \
  "$out/forgejo-runner-warm.txt" > "$out/bad.yaml"
refused "a privileged janitor" "$out/bad.yaml"

echo "==> Pinned versions agree"
tools_tag="$(yq '.toolsImage.tag' "$root/charts/forgejo-runner/values.yaml")"
[[ "$tools_tag" == "$(cat "$root/images/forge-runner/VERSION")" ]] \
  || fail "charts/forgejo-runner toolsImage.tag ($tools_tag) differs from images/forge-runner/VERSION"
# The forgejo Application runs the image tag of its values, ahead of the chart's appVersion (an
# LTS release): the rendered Deployment and the sidecar must both run it.
forgejo_tag="$(yq '.image.tag' "$root/values/forgejo/values.yaml")"
[[ "$forgejo_tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+-rootless$ ]] \
  || fail "values/forgejo/values.yaml image.tag ($forgejo_tag) is not a pinned rootless version"
deployed="$(yq 'select(.kind == "Deployment" and .metadata.name == "forgejo") | .spec.template.spec.containers[] | select(.name == "forgejo") | .image' \
  "$out/forgejo.yaml")"
[[ "$deployed" == "code.forgejo.org/forgejo/forgejo:$forgejo_tag" ]] \
  || fail "the forgejo chart deploys $deployed, not Forgejo $forgejo_tag"
image="$(yq '.extraContainers[] | select(.name == "register-runner") | .image | sub(".*:", "")' "$root/values/forgejo/values.yaml")"
[[ "$image" == "$forgejo_tag" ]] || fail "Forgejo image $image differs from the forgejo Application's ($forgejo_tag)"
echo "    tools image $tools_tag, Forgejo ${forgejo_tag%-rootless}"

echo "==> Scripts"
shellcheck "$root"/scripts/forge/*.sh "$root"/charts/forgejo-runner/files/*.sh \
  "$root"/scripts/ci/*.sh "$root"/test/ci/*.sh \
  "$root"/images/forge-runner/bin/* "$root"/test/forge/*.sh "$root"/test/lib/*.sh
python3 -c 'import ast, sys; [ast.parse(open(f).read(), f) for f in sys.argv[1:]]' \
  "$root"/charts/forge-config/scripts/*.py "$root"/scripts/forge/*.py "$root"/test/forge/*.py
python3 "$root/test/forge/restore_layout_test.py"
python3 "$root/test/forge/forge_config_globs_test.py"
python3 "$root/test/forge/restore_in_cluster_test.py"
bash "$root/test/forge/runner-janitor.sh"
bash "$root/test/ci/changed.sh"
"$root/test/forge/forge-volume.sh"
bash "$root/test/ci/npm-ci-cached.sh"
bash "$root/test/ci/publish-image.sh"

echo "==> BuildKit certificates"
"$root/scripts/forge/buildkit-certs.sh" "$out/certs" > /dev/null
openssl verify -CAfile "$out/certs/ca.pem" "$out/certs/server.pem" "$out/certs/client.pem"
openssl x509 -in "$out/certs/client.pem" -noout -ext extendedKeyUsage | grep -q 'TLS Web Client' \
  || fail "the client certificate is not for client authentication"

echo "OK: the forge package renders and passes its checks"
