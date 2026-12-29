#!/usr/bin/env bash
# Checks of the factory's backups with K8up (docs/backup.md#tests), run on pull requests:
#   1. the k8up Application: off by default, kept when turned off, its namespace `restricted`;
#      its chart rendered with the factory's values, validated (kubeconform) and held to Pod
#      Security `restricted` (Kyverno CLI), the operator and the chart's cleanup Job;
#   2. off by default changes nothing: no k8up Application, no backup source or declaration on
#      any Application, and factory-monitoring renders its K8up scrape and alerts only where
#      K8up's CRDs exist;
#   3. a service's `backup: true`: its declaration on top of its chart's values, charts/backup as
#      one more source; refused without the k8up Application. The forge's declaration: Forgejo's
#      pod carries the backup command K8up runs, in a container it has, selected by the Schedule;
#      the Schedule, its PodConfig and its repository's ExternalSecret agree with K8up's settings
#      and with the keys `technocomplex forge-secrets` writes; the pod K8up builds from the
#      PodConfig passes `restricted`, and fails it without the PodConfig's security settings.
#      The copy before an upgrade: charts/backup reads the service's values as its chart does, and
#      its chart's version; the forge's version (its image tag, the instance's winning) in the hook
#      and in the record of its data's version; the hook first among the PreSync hooks, kept until
#      the next sync, with its own rights in the namespace only, at `restricted`, running the
#      tested script (test/backup/pre_upgrade_test.py: its unit tests); nothing of it for a
#      service that names no version;
#   4. the common alerts, unit-tested with vmalert-tool (test/backup/k8up-alerts.test.yaml), and
#      the test itself fails on a broken rule;
#   5. the scripts: shellcheck, scripts/backup/backup-now.sh and snapshot-fetch.sh against a stub
#      of kubectl, snapshot-fetch.sh's helper pod at `restricted`; the rollback (rollback.sh,
#      sync-hold.sh) on a simulated upgrade of the forge (test/backup/rollback.sh).
# The forge's backup command and its restore against Forgejo itself are in
# test/backup/forgejo-dump.sh.
#
# Requires: helm, yq (v4), kubeconform, kyverno, vmalert-tool, shellcheck, python3. Needs network
# access to the chart repositories and to the CRD schema catalog.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
app() { yq ".applications.\"$1\"$2" "$root/apps/values.yaml"; }
vmrule_api=(--api-versions operator.victoriametrics.com/v1beta1/VMRule)
k8up_api=(--api-versions k8up.io/v1/Schedule)
# shellcheck source=test/lib/kubeconform-args.sh
source "$root/test/lib/kubeconform-args.sh"

echo "==> 1. The k8up Application"
[[ "$(app k8up .enabled)" == "false" ]] || fail "applications.k8up must be off by default"
[[ "$(app k8up '.pruneOnDisable // false')" == "false" ]] \
  || fail "applications.k8up must keep its resources when turned off (its CRDs hold every Schedule)"
[[ "$(app k8up '.namespaceLabels."pod-security.kubernetes.io/enforce"')" == "restricted" ]] \
  || fail "the namespace k8up must enforce Pod Security restricted"
(( $(app k8up .syncWave) < $(app forgejo .syncWave) )) || fail "k8up must sync before the services it backs up (its CRDs)"
helm template k8up "$(app k8up .chart.name)" --repo "$(app k8up .chart.repoURL)" --version "$(app k8up .chart.version)" \
  --namespace k8up --include-crds --values "$root/values/k8up/values.yaml" > "$out/k8up.yaml"
yq -i '(select(.metadata != null and .metadata.namespace == null and .kind != "CustomResourceDefinition" and (.kind | test("^Cluster") | not)) | .metadata.namespace) = "k8up"' \
  "$out/k8up.yaml"
echo "    $(yq -N 'select(.kind != null) | .kind' "$out/k8up.yaml" | sort | uniq -c | xargs)"
for crd in schedules podconfigs backups snapshots; do
  yq -e "select(.kind == \"CustomResourceDefinition\" and .metadata.name == \"$crd.k8up.io\")" "$out/k8up.yaml" > /dev/null \
    || fail "the k8up chart renders no CRD $crd.k8up.io"
done
operator_env() { yq "select(.kind == \"Deployment\") | .spec.template.spec.containers[0].env[] | select(.name == \"$1\") | .value" "$out/k8up.yaml"; }
[[ "$(operator_env BACKUP_SKIP_WITHOUT_ANNOTATION)" == "true" ]] \
  || fail "K8up must copy only the volumes annotated k8up.io/backup=true"
repo_secret="$(operator_env BACKUP_REPOSITORY_SECRET_NAME)"
[[ -n "$repo_secret" ]] || fail "K8up's operator has no repository Secret name"
k8up_image="$(yq 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "BACKUP_IMAGE") | .value' "$out/k8up.yaml")"
[[ "$k8up_image" =~ ^ghcr\.io/k8up-io/k8up:v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "K8up's job image is not pinned: $k8up_image"

echo "==> 2. Off by default changes nothing"
helm template root "$root/apps" --namespace argocd > "$out/apps.yaml"
yq -e 'select(.kind == "Application" and .metadata.name == "k8up")' "$out/apps.yaml" > /dev/null 2>&1 \
  && fail "the k8up Application is rendered while it is off"
all_on=()
for name in $(yq '.applications | keys | .[]' "$root/apps/values.yaml"); do all_on+=(--set "applications.$name.enabled=true"); done
helm template root "$root/apps" --namespace argocd --set externalSecrets.enabled=true "${all_on[@]}" > "$out/apps-all.yaml"
if grep -q -e '/backup.yaml$' -e 'path: charts/backup$' "$out/apps-all.yaml"; then
  fail "a backup is rendered while no application turns it on"
fi
[[ "$(yq '[.applications[] | select(has("backup"))] | length' "$root/apps/values.yaml")" -ge 1 ]] || fail "no application has a backup switch"
[[ "$(yq '[.applications[] | select(.backup == true)] | length' "$root/apps/values.yaml")" == 0 ]] || fail "a backup is on by default"
helm template factory-monitoring "$root/charts/factory-monitoring" --namespace monitoring "${vmrule_api[@]}" \
  > "$out/factory-monitoring-without.yaml"
yq -e 'select(.metadata.name == "factory-monitoring-k8up")' "$out/factory-monitoring-without.yaml" > /dev/null 2>&1 \
  && fail "factory-monitoring renders K8up's scrape or alerts without K8up"
helm template factory-monitoring "$root/charts/factory-monitoring" --namespace monitoring "${vmrule_api[@]}" "${k8up_api[@]}" \
  > "$out/factory-monitoring.yaml"
for kind in VMPodScrape VMRule; do
  yq -e "select(.kind == \"$kind\" and .metadata.name == \"factory-monitoring-k8up\")" "$out/factory-monitoring.yaml" > /dev/null \
    || fail "factory-monitoring renders no $kind for K8up where its CRDs exist"
done
# The operator's metrics name each service's namespace: the scrape keeps their label, and finds the
# operator's pod and port.
[[ "$(yq 'select(.kind == "VMPodScrape" and .metadata.name == "factory-monitoring-k8up") | .spec.podMetricsEndpoints[0].honorLabels' "$out/factory-monitoring.yaml")" == "true" ]] \
  || fail "K8up's scrape must keep the metrics' own namespace label (honorLabels)"
scrape_labels="$(yq -o json -I0 'select(.kind == "VMPodScrape" and .metadata.name == "factory-monitoring-k8up") | .spec.selector.matchLabels' "$out/factory-monitoring.yaml")"
pod_labels="$(yq -o json -I0 'select(.kind == "Deployment") | .spec.template.metadata.labels' "$out/k8up.yaml")"
python3 -c 'import json, sys; s, p = json.loads(sys.argv[1]), json.loads(sys.argv[2]); sys.exit(0 if all(p.get(k) == v for k, v in s.items()) else 1)' \
  "$scrape_labels" "$pod_labels" || fail "K8up's scrape ($scrape_labels) does not select its operator's pod ($pod_labels)"
port="$(yq 'select(.kind == "VMPodScrape" and .metadata.name == "factory-monitoring-k8up") | .spec.podMetricsEndpoints[0].port' "$out/factory-monitoring.yaml")"
yq -e "select(.kind == \"Deployment\") | .spec.template.spec.containers[0].ports[] | select(.name == \"$port\")" "$out/k8up.yaml" > /dev/null \
  || fail "K8up's operator has no port $port"
[[ "$(app k8up .namespace)" == "$(yq '.k8up.namespace' "$root/charts/factory-monitoring/values.yaml")" ]] \
  || fail "factory-monitoring looks for K8up's operator outside the k8up Application's namespace"

echo "==> 3. A service's backup: the forge's"
ns="$(app forgejo .namespace)"
on=(--set applications.forgejo.enabled=true --set applications.forgejo.backup=true --set applications.k8up.enabled=true)
if helm template root "$root/apps" --namespace argocd --set applications.forgejo.enabled=true \
  --set applications.forgejo.backup=true > /dev/null 2>&1; then
  fail "a backup renders without the k8up Application"
fi
if helm template root "$root/apps" --namespace argocd "${on[@]}" --set applications.forge-config.enabled=true \
  --set applications.forge-config.backup=true > /dev/null 2>&1; then
  fail "two backed-up services render in one namespace (they would share K8up's Secret k8up-repo)"
fi
helm template root "$root/apps" --namespace argocd --set infra.enabled=true --set externalSecrets.enabled=true "${on[@]}" \
  > "$out/apps-backup.yaml"
forgejo_app() { yq "select(.kind == \"Application\" and .metadata.name == \"forgejo\") | $1" "$out/apps-backup.yaml"; }
files="$(forgejo_app '.spec.sources[0].helm.valueFiles | join(" ")')"
# shellcheck disable=SC2016 # Argo CD's $factory and $infra, as written
[[ "$files" == '$factory/values/forgejo/values.yaml $factory/values/forgejo/backup.yaml $infra/values/forgejo/values.yaml' ]] \
  || fail "forgejo's value files with its backup on: $files"
param() { forgejo_app ".spec.sources[] | select(.path == \"charts/backup\") | .helm.parameters[] | select(.name == \"$1\") | .value"; }
[[ "$(param service)" == forgejo && "$(param externalSecret)" == true && "$(param store)" == platform ]] \
  || fail "forgejo's charts/backup source: service $(param service), externalSecret $(param externalSecret), store $(param store)"
# shellcheck disable=SC2016 # Argo CD's $factory and $infra, as written
[[ "$(forgejo_app '.spec.sources[] | select(.path == "charts/backup") | .helm.valueFiles | join(" ")')" \
  == '$factory/values/forgejo/values.yaml $factory/values/forgejo/backup.yaml $infra/values/forgejo/values.yaml $infra/values/forgejo/backup.yaml' ]] \
  || fail "charts/backup does not read forgejo's values (its version) and declaration, in its chart's order"
[[ "$(param chartVersion)" == "$(app forgejo .chart.version)" ]] || fail "charts/backup is not given forgejo's chart version: $(param chartVersion)"
helm template root "$root/apps" --namespace argocd "${on[@]}" --set applications.forgejo.sso=true --set externalSecrets.enabled=true \
  --set sso.cloudflareAccess.teamDomain=team.cloudflareaccess.com > "$out/apps-backup-sso.yaml"
# shellcheck disable=SC2016 # Argo CD's $factory, as written
[[ "$(yq 'select(.metadata.name == "forgejo") | .spec.sources[] | select(.path == "charts/backup") | .helm.valueFiles | join(" ")' "$out/apps-backup-sso.yaml")" \
  == '$factory/values/forgejo/values.yaml $factory/values/forgejo/sso.yaml $factory/values/forgejo/backup.yaml' ]] \
  || fail "with single sign-on, charts/backup does not read forgejo's values as its chart does"
helm template root "$root/apps" --namespace argocd "${on[@]}" > "$out/apps-backup-no-eso.yaml"
[[ "$(yq 'select(.metadata.name == "forgejo") | .spec.sources[] | select(.path == "charts/backup") | .helm.parameters[] | select(.name == "externalSecret") | .value' "$out/apps-backup-no-eso.yaml")" == false ]] \
  || fail "without External Secrets, charts/backup must not render an ExternalSecret"
# The declaration, as the two sources read it.
declaration="$root/values/forgejo/backup.yaml"
service_values=(--values "$root/values/forgejo/values.yaml" --values "$declaration")
helm lint --strict "$root/charts/backup" "${service_values[@]}" --set service=forgejo --set externalSecret=true > /dev/null
helm template forgejo-backup "$root/charts/backup" --namespace "$ns" "${service_values[@]}" \
  --set service=forgejo --set externalSecret=true > "$out/backup-all.yaml"
# The backup itself; the copy before an upgrade (its hooks and its record) is checked below.
yq 'select(.metadata.annotations."argocd.argoproj.io/hook" == null and .metadata.name != "forgejo-data-version")' \
  "$out/backup-all.yaml" > "$out/backup.yaml"
helm template forgejo-backup "$root/charts/backup" --namespace "$ns" "${service_values[@]}" --set service=forgejo \
  > "$out/backup-no-eso.yaml"
yq -e 'select(.kind == "ExternalSecret")' "$out/backup-no-eso.yaml" > /dev/null 2>&1 && fail "charts/backup renders an ExternalSecret without External Secrets"
schedule() { yq "${@:2}" "select(.kind == \"Schedule\") | $1" "$out/backup.yaml"; }
[[ "$(schedule .metadata.name)" == forgejo ]] || fail "charts/backup renders no Schedule named after the service"
podconfig="$(schedule .spec.podConfigRef.name)"
yq -e "select(.kind == \"PodConfig\" and .metadata.name == \"$podconfig\")" "$out/backup.yaml" > /dev/null \
  || fail "the Schedule's PodConfig $podconfig is not rendered"
# K8up reads the endpoint and the bucket from its fixed repository Secret: the Schedule and the
# ExternalSecret use that name and those keys, and the store keys are those forge-secrets writes.
for ref in .spec.backend.repoPasswordSecretRef.name .spec.backend.s3.accessKeyIDSecretRef.name .spec.backend.s3.secretAccessKeySecretRef.name; do
  [[ "$(schedule "$ref")" == "$repo_secret" ]] || fail "the Schedule's $ref is not K8up's repository Secret $repo_secret"
done
[[ "$(yq 'select(.kind == "ExternalSecret") | .spec.target.name' "$out/backup.yaml")" == "$repo_secret" ]] \
  || fail "the repository's ExternalSecret does not create K8up's Secret $repo_secret"
keys="$(yq 'select(.kind == "ExternalSecret") | [.spec.data[].secretKey] | sort | join(" ")' "$out/backup.yaml")"
want="$(printf '%s\n' "$(schedule .spec.backend.s3.endpointSecretKey)" "$(schedule .spec.backend.s3.bucketSecretKey)" \
  "$(schedule .spec.backend.repoPasswordSecretRef.key)" "$(schedule .spec.backend.s3.accessKeyIDSecretRef.key)" \
  "$(schedule .spec.backend.s3.secretAccessKeySecretRef.key)" | sort | xargs)"
[[ "$keys" == "$want" ]] || fail "the repository's ExternalSecret has keys '$keys', the Schedule reads '$want'"
for key in $(yq 'select(.kind == "ExternalSecret") | .spec.data[].remoteRef.key' "$out/backup.yaml"); do
  grep -q "\b$key\b" "$root/technocomplex/scripts/forge-secrets.sh" \
    || fail "the store key $key is not one technocomplex forge-secrets writes"
done
# Snapshots: tagged with the service's name; the prune forgets the scheduled ones only.
[[ "$(schedule '.spec.backup.tags | join(",")')" == "forgejo,scheduled" ]] || fail "the scheduled snapshots' tags: $(schedule '.spec.backup.tags')"
[[ "$(schedule '.spec.prune.retention.tags | join(",")')" == "scheduled" ]] \
  || fail "the prune must forget the scheduled snapshots only (a backup taken by hand stays)"
# Forgejo's pod: the backup command K8up runs, in the container it names, matching the Schedule's
# label selector; none of it without the declaration.
chart_ref=("oci://$(app forgejo .chart.repoURL)/$(app forgejo .chart.name)" --version "$(app forgejo .chart.version)")
helm template forgejo "${chart_ref[@]}" --namespace "$ns" --values "$root/values/forgejo/values.yaml" \
  --values "$declaration" > "$out/forgejo.txt" 2> /dev/null
helm template forgejo "${chart_ref[@]}" --namespace "$ns" --values "$root/values/forgejo/values.yaml" \
  > "$out/forgejo-without.txt" 2> /dev/null
grep -q 'k8up.io/' "$out/forgejo-without.txt" && fail "Forgejo's pod carries K8up's annotations without its backup on"
deployment() { yq "${@:2}" "select(.kind == \"Deployment\" and .metadata.name == \"forgejo\") | $1" "$out/forgejo.txt"; }
[[ "$(deployment '.spec.template.metadata.annotations."k8up.io/backupcommand"')" == forgejo\ dump\ * ]] \
  || fail "Forgejo's pod has no backup command for K8up"
container="$(deployment '.spec.template.metadata.annotations."k8up.io/backupcommand-container"')"
deployment ".spec.template.spec.containers[] | select(.name == \"$container\") | .name" | grep -qx "$container" \
  || fail "K8up's backup command runs in container $container, which Forgejo's pod does not have"
[[ "$(deployment '.spec.template.metadata.annotations."k8up.io/file-extension"')" == ".tar" ]] \
  || fail "the dump's file extension must be .tar"
selector="$(schedule '.spec.backup.labelSelectors[0].matchLabels' -o json -I0)"
labels="$(deployment '.spec.template.metadata.labels' -o json -I0)"
python3 -c 'import json, sys; s, p = json.loads(sys.argv[1]), json.loads(sys.argv[2]); sys.exit(0 if all(p.get(k) == v for k, v in s.items()) else 1)' \
  "$selector" "$labels" || fail "the Schedule's label selector ($selector) does not select Forgejo's pod ($labels)"
# The pod K8up builds for its jobs: the PodConfig's pod spec, its first container with K8up's
# image (K8up sets the name, the image, the command and the environment).
k8up_pod() { # PODCONFIG_FILE
  KIMAGE="$k8up_image" NS="$ns" yq 'select(.kind == "PodConfig") | {"apiVersion": "batch/v1", "kind": "Job",
    "metadata": {"name": "backup-" + .metadata.name + "-prebackup", "namespace": strenv(NS)},
    "spec": {"template": {"spec": (.spec.template.spec | .restartPolicy = "OnFailure"
      | .containers[0] = (.containers[0] | .name = "backup" | .image = strenv(KIMAGE)))}}}' "$1"
}
"$root/scripts/backup/snapshot-fetch.sh" "$ns" forgejo latest "$out/x.tar" --dry-run | sed 1d > "$out/snapshot-fetch-pod.yaml"
k8up_pod "$out/backup.yaml" > "$out/k8up-job.yaml"
# The CRD catalog lags behind the K8up the factory pins: its resources are validated against the
# pinned chart's CRDs.
kubeconform_crds "$out/k8up.yaml"
{
  printf -- '---\n'
  yq 'select(.kind == "Deployment" or .kind == "Job")' "$out/k8up.yaml"
  printf -- '---\n'
  cat "$out/snapshot-fetch-pod.yaml"
} >> "$out/k8up-job.yaml"
kubeconform_check "$out/k8up.yaml" "$out/backup-all.yaml" "$out/factory-monitoring.yaml" "$out/apps-backup.yaml" "$out/snapshot-fetch-pod.yaml"

echo "==> The copy before an upgrade"
# (yq prints an empty line for each document a select drops before a collect: removed.)
hooked() { yq "${@:2}" "select(.metadata.annotations.\"argocd.argoproj.io/hook\" == \"PreSync\") | $1" "$out/backup-all.yaml" | sed -e '/^$/d' -e '/^---$/d'; }
job() { yq "${@:2}" "select(.kind == \"Job\" and .metadata.name == \"forgejo-pre-upgrade-copy\") | $1" "$out/backup-all.yaml"; }
record() { yq "select(.kind == \"ConfigMap\" and .metadata.name == \"forgejo-data-version\") | $1" "$2"; }
tag="$(yq '.image.tag' "$root/values/forgejo/values.yaml")"
# The version: Forgejo's image tag, in the hook and in the record the sync applies.
[[ "$(job '.spec.template.spec.containers[0].env[] | select(.name == "VERSION") | .value')" == "$tag" ]] \
  || fail "the hook's version is not Forgejo's image tag $tag"
[[ "$(record .data.version "$out/backup-all.yaml")" == "$tag" ]] || fail "the record of the data's version is not $tag"
# Before anything else of the sync: the hook first among the PreSync hooks (its RBAC and script just
# before it), the record in the earliest wave, before Forgejo's resources.
[[ "$(job '.metadata.annotations."argocd.argoproj.io/hook-weight"')" == -100 ]] || fail "the hook does not run first"
for kind in ServiceAccount Role RoleBinding ConfigMap; do
  (( $(hooked "select(.kind == \"$kind\") | .metadata.annotations.\"argocd.argoproj.io/hook-weight\"") < -100 )) \
    || fail "the hook's $kind is not created before the hook"
done
[[ "$(hooked '.metadata.annotations."argocd.argoproj.io/hook-delete-policy"' | sort -u)" == BeforeHookCreation ]] \
  || fail "the hooks must stay until the next sync (the failed Job keeps the alert firing)"
[[ "$(record '.metadata.annotations."argocd.argoproj.io/sync-wave"' "$out/backup-all.yaml")" == -100 ]] || fail "the record is not applied first"
[[ "$(record '.metadata.annotations."argocd.argoproj.io/hook" // ""' "$out/backup-all.yaml")" == "" ]] || fail "the record must be a resource of the sync, not a hook"
[[ "$(job .spec.backoffLimit)" == 0 ]] || fail "a failed copy must fail the hook at once"
[[ "$(job '.spec.template.spec.serviceAccountName')" == forgejo-pre-upgrade-copy ]] || fail "the hook does not run as its service account"
# Its rights: the service's namespace only, no wildcard, no Secret; pods and volumes listed only
# (what K8up would back up), never read through exec nor changed.
[[ "$(yq 'select(.kind == "Role") | [.rules[] | .resources[]] | unique | sort | join(" ")' "$out/backup-all.yaml" | sed '/^$/d')" == "backups configmaps persistentvolumeclaims pods schedules snapshots" ]] \
  || fail "the hook's Role reaches more than its ConfigMaps, K8up's resources, and the pods and volumes it checks"
[[ "$(yq 'select(.kind == "Role") | .rules[] | select(.resources | contains(["pods"])) | .verbs | join(",")' "$out/backup-all.yaml" | sed '/^$/d')" == list ]] \
  || fail "the hook may do more than list the pods and volumes (exec, delete...)"
yq -o json 'select(.kind == "Role")' "$out/backup-all.yaml" | grep -q '"\*"' && fail "the hook's Role has a wildcard"
yq -e 'select(.kind == "ClusterRole" or .kind == "ClusterRoleBinding")' "$out/backup-all.yaml" > /dev/null 2>&1 && fail "the hook has rights outside the namespace"
# The script the hook runs is the tested one.
script_cm="$(job '.spec.template.spec.volumes[0].configMap.name')"
[[ "$(yq "select(.kind == \"ConfigMap\" and .metadata.name == \"$script_cm\") | .data.\"pre_upgrade.py\"" "$out/backup-all.yaml" | sed '/^---$/d')" \
  == "$(cat "$root/charts/backup/scripts/pre_upgrade.py")" ]] || fail "the hook's script is not charts/backup/scripts/pre_upgrade.py"
# The instance's own version wins, as in Forgejo's chart: an instance staying on 15.
printf 'image:\n  tag: 15.0.14-rootless\n' > "$out/instance-values.yaml"
helm template forgejo-backup "$root/charts/backup" --namespace "$ns" "${service_values[@]}" --values "$out/instance-values.yaml" \
  --set service=forgejo > "$out/backup-15.yaml"
[[ "$(record .data.version "$out/backup-15.yaml")" == 15.0.14-rootless ]] || fail "the instance's version does not reach the record"
# The chart's version, when a declaration names it; a key that is not set fails the render.
helm template forgejo-backup "$root/charts/backup" --namespace "$ns" "${service_values[@]}" --set service=forgejo \
  --set chartVersion=1.2.3 --set 'backup.preUpgrade.versionKeys={image.tag,chartVersion}' > "$out/backup-chart.yaml"
[[ "$(record .data.version "$out/backup-chart.yaml")" == "$tag 1.2.3" ]] || fail "the chart's version is not part of the version"
if helm template forgejo-backup "$root/charts/backup" --namespace "$ns" --values "$declaration" --set service=forgejo > /dev/null 2>&1; then
  fail "a version key that is not set renders"
fi
# A service that names no version gets nothing of it.
helm template forgejo-backup "$root/charts/backup" --namespace "$ns" "${service_values[@]}" --set service=forgejo \
  --set 'backup.preUpgrade.versionKeys=null' > "$out/backup-no-copy.yaml"
yq -e 'select(.metadata.annotations."argocd.argoproj.io/hook" != null or .metadata.name == "forgejo-data-version")' "$out/backup-no-copy.yaml" > /dev/null 2>&1 \
  && fail "a service that names no version gets the copy before an upgrade"
python3 -I "$root/test/backup/pre_upgrade_test.py" > "$out/pre-upgrade.txt" 2>&1 || { cat "$out/pre-upgrade.txt" >&2; fail "the hook fails its unit tests"; }
echo "    the version and its record, the hook first with its own rights, the instance's version, opt-in; $(grep -E '^Ran ' "$out/pre-upgrade.txt")"
job '.' > "$out/pre-upgrade-job.yaml"
{ printf -- '---\n'; cat "$out/pre-upgrade-job.yaml"; } >> "$out/k8up-job.yaml"

echo "==> Pod Security"
policy="$out/policy.yaml"
cat > "$policy" <<POLICY
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: k8up-pod-security
spec:
  validationFailureAction: Enforce
  background: false
  rules:
    - name: restricted
      match:
        any:
          - resources:
              kinds: [Pod]
              namespaces: [k8up, $ns]
      validate:
        podSecurity:
          level: restricted
          version: latest
POLICY
kyverno apply "$policy" --resource "$out/k8up-job.yaml" --remove-color > "$out/kyverno.txt" 2>&1 \
  || { cat "$out/kyverno.txt" >&2; fail "K8up's operator, its cleanup Job, its job pod, snapshot-fetch.sh's pod or the pre-upgrade hook in $ns break Pod Security restricted"; }
summary="$(grep -E '^pass: [0-9]+, fail: [0-9]+' "$out/kyverno.txt" | tail -1)"
[[ "$summary" =~ ^pass:\ 5,\ fail:\ 0, ]] || { cat "$out/kyverno.txt" >&2; fail "expected 5 passes: $summary"; }
echo "    the operator, the cleanup Job, K8up's job pod, snapshot-fetch.sh's pod and the pre-upgrade hook in $ns: $summary"
yq '(select(.kind == "PodConfig") | .spec.template.spec) |= del(.securityContext) | (select(.kind == "PodConfig") | .spec.template.spec.containers[0]) |= del(.securityContext)' \
  "$out/backup.yaml" > "$out/bare.yaml"
k8up_pod "$out/bare.yaml" > "$out/bad.yaml"
if kyverno apply "$policy" --resource "$out/bad.yaml" --remove-color > "$out/bad.txt" 2>&1 \
  && grep -qE '^pass: [0-9]+, fail: 0,' "$out/bad.txt"; then
  cat "$out/bad.txt" >&2
  fail "K8up's job pod passes restricted without the PodConfig's security settings: the check checks nothing"
fi
echo "    without the PodConfig's security settings, the job pod is refused"

echo "==> 4. The common alerts"
yq 'select(.kind == "VMRule" and .metadata.name == "factory-monitoring-k8up") | .spec' "$out/factory-monitoring.yaml" \
  > "$out/k8up-rules.yaml"
cp "$root/test/backup/k8up-alerts.test.yaml" "$out/"
(cd "$out" && vmalert-tool unittest --files k8up-alerts.test.yaml --disableAlertgroupLabel > "$out/rules.txt" 2>&1) \
  || { cat "$out/rules.txt" >&2; fail "the K8up alerts fail their unit tests"; }
echo "    $(grep -c '^  - name:' "$root/test/backup/k8up-alerts.test.yaml") cases pass"
# A broken rule fails the tests: a missing backup no longer counted, a failure no longer seen, a
# failed pre-upgrade copy no longer found.
for mutation in 's/unless on \(namespace\)/and on (namespace)/' 's/k8up_schedule_last_job_succeeded == 0/k8up_schedule_last_job_succeeded == 2/' \
  's/-pre-upgrade-copy"/-copy-before-upgrade"/'; do
  sed -E "$mutation" "$out/factory-monitoring.yaml" | yq 'select(.kind == "VMRule" and .metadata.name == "factory-monitoring-k8up") | .spec' \
    > "$out/k8up-rules.yaml"
  if (cd "$out" && vmalert-tool unittest --files k8up-alerts.test.yaml --disableAlertgroupLabel > /dev/null 2>&1); then
    fail "the unit tests pass on a broken rule ($mutation)"
  fi
done
echo "    a broken rule fails them"

echo "==> 5. Scripts"
(cd "$root" && shellcheck scripts/backup/*.sh scripts/forge/restore-snapshot.sh test/backup/*.sh test/lib/*.sh)
# backup-now.sh against a stub of kubectl: the Schedule above, Forgejo's pod (Running, with its
# backup command; none with $out/no-pod), a Backup that succeeds (copying nothing with
# $out/nothing; failing with $out/fail, its job pod's logs then caught), its snapshot.
mkdir -p "$out/bin"
yq 'select(.kind == "Schedule")' "$out/backup.yaml" > "$out/schedule.yaml"
cat > "$out/bin/kubectl" <<STUB
#!/bin/sh
echo "\$*" >> "$out/kubectl.log"
case "\$*" in
  *"get schedules.k8up.io forgejo -o yaml") cat "$out/schedule.yaml" ;;
  *"get schedules.k8up.io"*) exit 1 ;;
  *"get pods -l app.kubernetes.io/instance=forgejo,app.kubernetes.io/name=forgejo -o json")
    if [ -e "$out/no-access" ]; then echo 'Error from server (Forbidden): pods is forbidden' >&2; exit 1; fi
    if [ -e "$out/no-pod" ]; then echo '{"items": []}'; else
      echo '{"items": [{"metadata": {"name": "forgejo-1", "annotations": {"k8up.io/backupcommand": "forgejo dump"}}, "status": {"phase": "Running"}},
        {"metadata": {"name": "forgejo-0", "deletionTimestamp": "x", "annotations": {"k8up.io/backupcommand": "forgejo dump"}}, "status": {"phase": "Running"}}]}'
    fi ;;
  *"get persistentvolumeclaims -l app.kubernetes.io/instance=forgejo,app.kubernetes.io/name=forgejo -o json")
    echo '{"items": [{"metadata": {"name": "forgejo-data"}, "status": {"phase": "Bound"}}]}' ;;
  *"create -f -") cat > "$out/created.yaml" ;;
  *"get backups.k8up.io"*"].message}") if [ -e "$out/nothing" ]; then printf 'nothing to backup'; fi ;;
  *"get backups.k8up.io"*)
    # A failed Backup fails once its job pod has run (two polls).
    if [ -e "$out/fail" ]; then
      echo x >> "$out/polls"
      if [ "\$(wc -l < "$out/polls")" -ge 2 ]; then printf Failed; fi
    else printf Succeeded; fi ;;
  *"get jobs -l k8up.io/owned-by=backup_"*) if [ -e "$out/fail" ]; then echo job/backup-x-prebackup; fi ;;
  *"get pods -l job-name=backup-x-prebackup -o json")
    # The pod, its container restarted once; gone once the Job has failed: its logs only as it ran.
    if [ "\$(wc -l < "$out/polls")" -lt 2 ]; then
      echo '{"items": [{"metadata": {"name": "backup-x-prebackup-abc"}, "status": {"phase": "Running", "containerStatuses": [{"restartCount": 1, "state": {"running": {}}}]}}]}'
    else echo '{"items": []}'; fi ;;
  *"logs pod/backup-x-prebackup-abc --all-containers --previous --tail=100") echo 'first try: Unauthorized' ;;
  *"logs pod/backup-x-prebackup-abc --all-containers --tail=100") echo 'restic init: client.BucketExists: Unauthorized' ;;
  *"get snapshots.k8up.io -o yaml")
    # Before the Backup: the old snapshot only (a scheduled one, dated later); after: its own too.
    printf 'items:\n- spec: {id: %s, date: "2999-01-01T00:00:00Z", paths: [/forgejo-forgejo.tar]}\n' "\$(printf old | sha256sum | cut -c1-64)"
    if [ -e "$out/created.yaml" ]; then
      printf -- '- spec: {id: %s, date: "2000-01-01T00:00:00Z", paths: [/forgejo-forgejo.tar]}\n' "\$(printf new | sha256sum | cut -c1-64)"
    fi ;;
  *) exit 2 ;;
esac
STUB
chmod +x "$out/bin/kubectl"
now() { PATH="$out/bin:$PATH" "$root/scripts/backup/backup-now.sh" "$@"; }
now "$ns" forgejo --tag pre-upgrade --tag forgejo-15.0.14 --name forgejo-pre-upgrade > "$out/now.txt" 2>&1 \
  || { cat "$out/now.txt" >&2; fail "backup-now.sh failed"; }
created() { yq "$1" "$out/created.yaml"; }
[[ "$(created '.kind + " " + .metadata.namespace + "/" + .metadata.name')" == "Backup $ns/forgejo-pre-upgrade" ]] \
  || fail "backup-now.sh created $(created '.kind + " " + .metadata.name')"
[[ "$(created '.spec.tags | join(",")')" == "forgejo,pre-upgrade,forgejo-15.0.14,forgejo-pre-upgrade" ]] \
  || fail "the Backup's tags: $(created '.spec.tags | join(",")') (the Schedule's but scheduled, those given, its name)"
[[ "$(created '.metadata.labels."k8up.io/schedule-name"')" == forgejo ]] || fail "the Backup does not count for its Schedule (label)"
same() { [[ "$(yq -o json -I0 "$1" "$out/created.yaml")" == "$(yq -o json -I0 "$2" "$out/schedule.yaml")" ]]; }
same .spec.backend .spec.backend || fail "the Backup's repository is not the Schedule's"
[[ "$(created '.spec.podConfigRef.name')" == "$podconfig" ]] || fail "the Backup does not run with the Schedule's PodConfig"
[[ "$(created '.spec | has("schedule")')" == false ]] || fail "the Backup keeps the Schedule's timing"
same .spec.labelSelectors .spec.backup.labelSelectors \
  || fail "the Backup does not select Forgejo's pod as the Schedule does"
[[ "$(tail -1 "$out/now.txt")" == "snapshot $(printf new | sha256sum | cut -c1-64) 2000-01-01T00:00:00Z /forgejo-forgejo.tar" ]] \
  || fail "backup-now.sh does not end with its own snapshot (not the newest): $(tail -1 "$out/now.txt")"
grep -qx 'To back up: pod/forgejo-1.' "$out/now.txt" \
  || fail "backup-now.sh does not name Forgejo's Running pod alone (not the one being deleted, nor an unannotated volume)"
# Nothing to back up (Forgejo's pod restarting): no Backup, after --pod-wait.
rm -f "$out/created.yaml"
touch "$out/no-pod"
if now "$ns" forgejo --pod-wait 0 > "$out/now-nopod.txt" 2>&1; then fail "backup-now.sh backs up with no pod to back up"; fi
grep -q 'nothing for K8up to back up' "$out/now-nopod.txt" || { cat "$out/now-nopod.txt" >&2; fail "backup-now.sh does not say why"; }
[[ ! -e "$out/created.yaml" ]] || fail "backup-now.sh created a Backup with nothing to back up"
rm -f "$out/no-pod"
# No access to the pods is not "nothing to back up": it fails at once, saying so.
touch "$out/no-access"
if now "$ns" forgejo > "$out/now-noaccess.txt" 2>&1; then fail "backup-now.sh backs up without listing the pods"; fi
grep -q 'cannot list the pods and volumes' "$out/now-noaccess.txt" || { cat "$out/now-noaccess.txt" >&2; fail "backup-now.sh hides kubectl's error"; }
[[ ! -e "$out/created.yaml" ]] || fail "backup-now.sh created a Backup without listing the pods"
rm -f "$out/no-access"
# A Backup K8up ends 'nothing to backup' (the pod went in between) fails too.
touch "$out/nothing"
if now "$ns" forgejo > "$out/now-nothing.txt" 2>&1; then fail "backup-now.sh accepts a Backup that copied nothing"; fi
grep -q "ended 'nothing to backup'" "$out/now-nothing.txt" || { cat "$out/now-nothing.txt" >&2; fail "backup-now.sh does not say the Backup copied nothing"; }
rm -f "$out/nothing" "$out/created.yaml"
# A Backup that fails: the logs of its job pod, caught while it ran, are printed.
touch "$out/fail"
: > "$out/polls"
if now "$ns" forgejo > "$out/now-fail.txt" 2>&1; then fail "backup-now.sh accepts a failed Backup"; fi
for want in 'restic init: client.BucketExists: Unauthorized' 'first try: Unauthorized' 'failed (the last lines of its job pods above'; do
  grep -qF "$want" "$out/now-fail.txt" || { cat "$out/now-fail.txt" >&2; fail "backup-now.sh does not show its job pod's log: $want"; }
done
[[ "$(grep -c Unauthorized "$out/now-fail.txt")" == 2 ]] || { cat "$out/now-fail.txt" >&2; fail "backup-now.sh shows a log twice"; }
[[ "$(grep -n 'first try' "$out/now-fail.txt" | cut -d: -f1)" -lt "$(grep -n 'restic init' "$out/now-fail.txt" | cut -d: -f1)" ]] \
  || fail "backup-now.sh shows the last attempt before the earlier one"
rm -f "$out/fail" "$out/polls" "$out/created.yaml"
for bad in '--tag scheduled' '--tag a,b' '--name Bad_Name' '--timeout 0'; do
  # shellcheck disable=SC2086 # the options are split on purpose
  if now "$ns" forgejo $bad --dry-run > /dev/null 2>&1; then fail "backup-now.sh accepts $bad"; fi
done
if now "$ns" missing --dry-run > /dev/null 2>&1; then fail "backup-now.sh accepts a missing Schedule"; fi
rm -f "$out/created.yaml"
now "$ns" forgejo --dry-run > "$out/dry.txt" 2>&1 || { cat "$out/dry.txt" >&2; fail "backup-now.sh --dry-run failed"; }
[[ ! -e "$out/created.yaml" ]] || fail "backup-now.sh --dry-run created the Backup"
[[ "$(sed 1d "$out/dry.txt" | yq '.spec.tags | join(",")')" =~ ^forgejo,manual,forgejo-manual-[0-9]{8}-[0-9]{6}$ ]] \
  || fail "a Backup without --tag is not tagged manual and its name: $(sed 1d "$out/dry.txt" | yq '.spec.tags')"
echo "    backup-now.sh: a Backup from the Schedule, its tags, its snapshot; nothing to back up refused; a failed job's log shown; refusals; --dry-run"

# snapshot-fetch.sh against a stub of kubectl: the latest snapshot of the service, streamed to a file
# (cut short as many times as $out/cuts has lines, kubectl exiting with the line's status, then
# whole); the helper pod gives the SHA-256 of what restic stored.
dump_id="$(printf dump | sha256sum | cut -c1-64)"
printf 'a dump\n' > "$out/dump-content"
cat > "$out/bin/kubectl" <<STUB
#!/bin/sh
echo "\$*" >> "$out/kubectl.log"
case "\$*" in
  *"get secret k8up-repo -o name") echo secret/k8up-repo ;;
  *"delete pod snapshot-fetch"*) ;;
  *"apply -f -") cat > "$out/fetch-pod.yaml" ;;
  *"wait --for=condition=Ready pod/snapshot-fetch"*) ;;
  *"exec snapshot-fetch -- sh -c"*" snapshots --json --host $ns --tag forgejo latest")
    printf '[{"time":"2026-12-28T02:17:00Z","paths":["/forgejo-forgejo.tar"],"tags":["forgejo","scheduled"],"id":"%s"}]\n' "$dump_id" ;;
  *"exec snapshot-fetch -- sh -c"*"dump-failed"*"restic $dump_id /forgejo-forgejo.tar") sha256sum < "$out/dump-content" ;;
  *"exec snapshot-fetch -- sh -c"*" dump $dump_id /forgejo-forgejo.tar")
    if [ -s "$out/cuts" ]; then
      code=\$(head -1 "$out/cuts"); sed -i 1d "$out/cuts"; head -c 3 "$out/dump-content"; exit "\$code"
    else cat "$out/dump-content"; fi ;;
  *) echo "unexpected: \$*" >&2; exit 2 ;;
esac
STUB
: > "$out/kubectl.log"
fetch() { PATH="$out/bin:$PATH" "$root/scripts/backup/snapshot-fetch.sh" "$@"; }
fetch "$ns" forgejo latest "$out/fetched.tar" > "$out/fetch.txt" 2>&1 || { cat "$out/fetch.txt" "$out/kubectl.log" >&2; fail "snapshot-fetch.sh failed"; }
cmp -s "$out/fetched.tar" "$out/dump-content" || fail "snapshot-fetch.sh does not write the snapshot's content"
(cd "$out" && sha256sum --check --quiet fetched.tar.sha256) || fail "snapshot-fetch.sh's checksum does not match"
grep -q "delete pod snapshot-fetch" <(tail -1 "$out/kubectl.log") || fail "snapshot-fetch.sh leaves its helper pod"
if fetch "$ns" forgejo latest "$out/fetched.tar" > /dev/null 2>&1; then fail "snapshot-fetch.sh overwrites a file"; fi
if fetch "$ns" forgejo not-an-id "$out/other.tar" > /dev/null 2>&1; then fail "snapshot-fetch.sh accepts a bad snapshot"; fi
# A stream cut short (kubectl exec may end early without an error): fetched again, then refused.
printf '0\n1\n' > "$out/cuts"
fetch "$ns" forgejo latest "$out/retried.tar" > "$out/fetch-cut.txt" 2>&1 || { cat "$out/fetch-cut.txt" >&2; fail "snapshot-fetch.sh does not fetch a cut stream again"; }
cmp -s "$out/retried.tar" "$out/dump-content" || fail "snapshot-fetch.sh keeps a cut stream"
[[ "$(grep -c 'the stream was cut or changed' "$out/fetch-cut.txt")" == 2 ]] || fail "snapshot-fetch.sh does not say the stream was cut"
grep -q 'kubectl exit 1' "$out/fetch-cut.txt" || fail "snapshot-fetch.sh does not fetch again after kubectl fails"
printf '0\n0\n1\n' > "$out/cuts"
if fetch "$ns" forgejo latest "$out/cut.tar" > "$out/fetch-cut.txt" 2>&1; then fail "snapshot-fetch.sh accepts a stream cut three times"; fi
grep -q 'three fetches differ' "$out/fetch-cut.txt" || { cat "$out/fetch-cut.txt" >&2; fail "snapshot-fetch.sh does not say why"; }
[[ ! -e "$out/cut.tar" && ! -e "$out/cut.tar.partial" ]] || fail "snapshot-fetch.sh leaves a cut file"
rm -f "$out/cuts"
echo "    snapshot-fetch.sh: the latest snapshot streamed to a file with its checksum, the pod deleted; a cut stream fetched again, then refused; refusals"

"$root/test/backup/rollback.sh" > "$out/rollback.txt" 2>&1 || { cat "$out/rollback.txt" >&2; fail "the rollback test failed"; }
echo "    rollback.sh and sync-hold.sh on a simulated upgrade of the forge (test/backup/rollback.sh)"

echo "OK: K8up and the services' backups render and pass their checks"
