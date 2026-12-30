#!/usr/bin/env bash
# Render every manifest of the bootstrap and validate it offline-style with kubeconform, then
# check the pod templates for the API server's rules that schemas do not carry
# (test/lib/pod_rules.py: a container name used twice in a pod, ...).
#
# Requires: helm, yq (v4), kubeconform, python3. Needs network access to the chart repositories
# and to the CRD schema catalog.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT

# shellcheck source=test/lib/kubeconform-args.sh
source "$root/test/lib/kubeconform-args.sh"

echo "==> Root application"
kubeconform_check "$root/bootstrap/root-app.yaml"

echo "==> App-of-apps chart"
helm lint --strict "$root/apps"
helm template root "$root/apps" --namespace argocd > "$out/apps.yaml"
helm template root "$root/apps" --namespace argocd --set infra.enabled=true > "$out/apps-infra.yaml"
# Every application turned on, with External Secrets.
all_on=()
for name in $(yq '.applications | keys | .[]' "$root/apps/values.yaml"); do
  all_on+=(--set "applications.$name.enabled=true")
done
helm template root "$root/apps" --namespace argocd --set infra.enabled=true \
  "${all_on[@]}" > "$out/apps-all.yaml"
helm template root "$root/apps" --namespace argocd --set infra.enabled=true \
  --set externalSecrets.enabled=true "${all_on[@]}" > "$out/apps-external-secrets.yaml"
kubeconform_check "$out/apps.yaml" "$out/apps-infra.yaml" \
  "$out/apps-all.yaml" "$out/apps-external-secrets.yaml"
for name in $(yq '.applications | to_entries | .[] | select(.value.externalSecrets) | .key' "$root/apps/values.yaml"); do
  yq -e "select(.metadata.name == \"$name\") | .spec.sources[] | select(.path == \"charts/component-secrets\")" \
    "$out/apps-external-secrets.yaml" > /dev/null \
    || { echo "FAIL: $name has no component-secrets source with External Secrets on" >&2; exit 1; }
done
if yq -e '.spec.sources[] | select(.path == "charts/component-secrets")' "$out/apps-all.yaml" > /dev/null 2>&1; then
  echo "FAIL: a component-secrets source is rendered with External Secrets off" >&2
  exit 1
fi

echo "==> Single sign-on"
# Off by default: no tool reads sso.yaml, no charts/sso source.
sso_apps="$(yq '.applications | to_entries | .[] | select(.value | has("sso")) | .key' "$root/apps/values.yaml" | xargs)"
[[ "$sso_apps" == "forgejo" ]] \
  || { echo "FAIL: applications with an sso switch: '$sso_apps', expected 'forgejo'" >&2; exit 1; }
if grep -q -e '/sso.yaml$' -e 'path: charts/sso$' "$out/apps-external-secrets.yaml"; then
  echo "FAIL: single sign-on is rendered while no application turns it on" >&2
  exit 1
fi
sso_on=(--set externalSecrets.enabled=true --set sso.cloudflareAccess.teamDomain=example.cloudflareaccess.com)
for name in $sso_apps; do sso_on+=(--set "applications.$name.sso=true"); done
helm template root "$root/apps" --namespace argocd --set infra.enabled=true "${all_on[@]}" \
  "${sso_on[@]}" > "$out/apps-sso.yaml"
kubeconform_check "$out/apps-sso.yaml"
for name in $sso_apps; do
  # Its sso.yaml between the factory's defaults and the instance's values, and its Secret from
  # charts/sso in its own Application.
  files="$(yq -N "select(.metadata.name == \"$name\") | .spec.sources[0].helm.valueFiles[]" "$out/apps-sso.yaml" | xargs)"
  [[ "$files" == "\$factory/values/$name/values.yaml \$factory/values/$name/sso.yaml \$infra/values/$name/values.yaml" ]] \
    || { echo "FAIL: $name: value files with sso on: $files" >&2; exit 1; }
  tool="$(yq -N "select(.metadata.name == \"$name\") | .spec.sources[] | select(.path == \"charts/sso\") | .helm.parameters[] | select(.name == \"tool\") | .value" "$out/apps-sso.yaml")"
  [[ "$tool" == "$name" ]] || { echo "FAIL: $name has no charts/sso source for itself" >&2; exit 1; }
done
# Refused without External Secrets, without a team domain, or on a tool without sso.yaml.
if helm template root "$root/apps" --namespace argocd --set applications.forgejo.enabled=true \
  --set applications.forgejo.sso=true --set sso.cloudflareAccess.teamDomain=example.cloudflareaccess.com > /dev/null 2>&1; then
  echo "FAIL: sso renders without External Secrets" >&2
  exit 1
fi
if helm template root "$root/apps" --namespace argocd --set externalSecrets.enabled=true \
  --set applications.forgejo.enabled=true --set applications.forgejo.sso=true > /dev/null 2>&1; then
  echo "FAIL: sso renders without a team domain" >&2
  exit 1
fi
if helm template root "$root/apps" --namespace argocd "${sso_on[@]}" --set applications.monitoring.sso=true > /dev/null 2>&1; then
  echo "FAIL: sso renders on a tool that does not support it" >&2
  exit 1
fi
# charts/sso: one ExternalSecret per tool, and only a Cloudflare Access team domain.
for name in $sso_apps; do
  helm lint --strict "$root/charts/sso" --set "tool=$name" \
    --set cloudflareAccess.teamDomain=example.cloudflareaccess.com > /dev/null
  helm template "$name-sso" "$root/charts/sso" --namespace "$(yq ".applications.\"$name\".namespace" "$root/apps/values.yaml")" \
    --set "tool=$name" --set cloudflareAccess.teamDomain=example.cloudflareaccess.com > "$out/$name-sso.yaml"
  kubeconform_check "$out/$name-sso.yaml"
done
[[ "$(yq '.spec.target.template.data.discoveryURL' "$out/forgejo-sso.yaml")" == \
   'https://example.cloudflareaccess.com/cdn-cgi/access/sso/oidc/{{ .clientID }}/.well-known/openid-configuration' ]] \
  || { echo "FAIL: the discovery URL of forgejo-oidc is not Cloudflare Access's" >&2; exit 1; }
for bad in example.com https://example.cloudflareaccess.com 'x.cloudflareaccess.com/y'; do
  if helm template x "$root/charts/sso" --set tool=forgejo --set "cloudflareAccess.teamDomain=$bad" > /dev/null 2>&1; then
    echo "FAIL: charts/sso accepts the team domain $bad" >&2
    exit 1
  fi
done

echo "==> Resources finalizer (pruneOnDisable)"
# Exactly these Applications prune their resources when turned off: stateless or job-only
# components (docs/values-contract.md#turn-a-component-off). Changing the list in apps/values.yaml
# means changing it here too, on purpose.
expected_prune="agent-gateway agent-reader buildkit factory-monitoring forge-config forge-mcp forgejo-runner grafana-mcp kubernetes-mcp renovate traefik-default-certificate"
finalizer=resources-finalizer.argocd.argoproj.io
with_finalizer() {
  yq -N "select(.kind == \"Application\") | select((.metadata.finalizers // []) | contains([\"$finalizer\"])) | .metadata.name" "$1" \
    | sort | xargs
}
actual_prune="$(with_finalizer "$out/apps-all.yaml")"
if [[ "$actual_prune" != "$expected_prune" ]]; then
  echo "FAIL: Applications with the resources finalizer: '$actual_prune', expected '$expected_prune'" >&2
  exit 1
fi
[[ "$(with_finalizer "$out/apps-external-secrets.yaml")" == "$expected_prune" ]] \
  || { echo "FAIL: the resources finalizer changes with External Secrets on" >&2; exit 1; }
# Only that finalizer, and no other: Argo CD's background variant or a typo would go unnoticed.
others="$(yq -N '.metadata.finalizers // [] | .[]' "$out/apps-all.yaml" | grep -vx "$finalizer" || true)"
[[ -z "$others" ]] || { echo "FAIL: unexpected finalizers: $others" >&2; exit 1; }
# The root application never cascades: deleting it must leave the factory running.
[[ "$(yq '.metadata.finalizers // [] | length' "$root/bootstrap/root-app.yaml")" == "0" ]] \
  || { echo "FAIL: the root application has a finalizer" >&2; exit 1; }
# The setting works both ways, for an instance that overrides a default, also as a string (a
# root application parameter with forceString).
helm template root "$root/apps" --namespace argocd "${all_on[@]}" \
  --set-string applications.forge-config.pruneOnDisable=false --set applications.monitoring.pruneOnDisable=true \
  > "$out/apps-override.yaml"
overridden=" $(with_finalizer "$out/apps-override.yaml") "
[[ "$overridden" != *" forge-config "* && "$overridden" == *" monitoring "* ]] \
  || { echo "FAIL: pruneOnDisable overrides are not applied" >&2; exit 1; }

echo "==> Applications"
# As Argo CD passes the cluster's API versions to Helm: content that renders only with the
# monitoring stack's custom resources (alert rules), KEDA's (the forge runner's ScaledObject,
# ScaledJob and token) or K8up's (its scrape and alerts) is rendered and validated too.
api_versions=(--api-versions operator.victoriametrics.com/v1beta1/VMRule
  --api-versions keda.sh/v1alpha1/ScaledJob --api-versions keda.sh/v1alpha1/ScaledObject
  --api-versions keda.sh/v1alpha1/TriggerAuthentication --api-versions k8up.io/v1/Schedule)
# The CRD catalog lags behind the K8up the factory pins: K8up's resources (the services' Schedules
# and PodConfigs of charts/backup) are validated against the CRDs of the k8up Application's chart.
k8up_app="$(yq '.applications.k8up.chart' "$root/apps/values.yaml")"
helm template k8up "$(yq '.name' <<<"$k8up_app")" --repo "$(yq '.repoURL' <<<"$k8up_app")" \
  --version "$(yq '.version' <<<"$k8up_app")" --include-crds > "$out/k8up-crds.txt"
kubeconform_crds "$out/k8up-crds.txt"
# Every application, even those off by default. Values an instance must provide come from
# test/bootstrap/values/<name>.yaml.
for name in $(yq '.applications | keys | .[]' "$root/apps/values.yaml"); do
  app="$(yq ".applications.\"$name\"" "$root/apps/values.yaml")"
  namespace="$(yq '.namespace' <<<"$app")"
  release="$(yq ".releaseName // \"$name\"" <<<"$app")"
  values=()
  if [[ -f "$root/values/$name/values.yaml" ]]; then
    values=(--values "$root/values/$name/values.yaml")
  fi
  if [[ -f "$root/test/bootstrap/values/$name.yaml" ]]; then
    values+=(--values "$root/test/bootstrap/values/$name.yaml")
  fi

  if [[ "$(yq '.chart != null' <<<"$app")" == "true" ]]; then
    repo="$(yq '.chart.repoURL' <<<"$app")"
    chart="$(yq '.chart.name' <<<"$app")"
    version="$(yq '.chart.version' <<<"$app")"
    echo "--> $name: $chart $version from $repo"
    # A repoURL without a scheme is an OCI registry (Argo CD's convention).
    if [[ "$repo" == *://* ]]; then
      chart_ref=("$chart" --repo "$repo")
    else
      chart_ref=("oci://$repo/$chart")
    fi
    helm template "$release" "${chart_ref[@]}" --version "$version" "${api_versions[@]}" \
      --namespace "$namespace" --include-crds ${values[@]+"${values[@]}"} > "$out/$name.yaml"
  else
    path="$(yq '.path' <<<"$app")"
    echo "--> $name: $path"
    helm template "$release" "$root/$path" --namespace "$namespace" --include-crds "${api_versions[@]}" \
      ${values[@]+"${values[@]}"} > "$out/$name.yaml"
  fi
  kubeconform_check "$out/$name.yaml"

  # With single sign-on on: sso.yaml right after the factory's defaults, as in the Application.
  if [[ -f "$root/values/$name/sso.yaml" ]]; then
    echo "--> $name: with values/$name/sso.yaml"
    sso_values=(--values "$root/values/$name/values.yaml" --values "$root/values/$name/sso.yaml")
    if [[ -f "$root/test/bootstrap/values/$name.yaml" ]]; then
      sso_values+=(--values "$root/test/bootstrap/values/$name.yaml")
    fi
    if [[ "$(yq '.chart != null' <<<"$app")" == "true" ]]; then
      helm template "$release" "${chart_ref[@]}" --version "$version" "${api_versions[@]}" \
        --namespace "$namespace" "${sso_values[@]}" > "$out/$name-with-sso.yaml"
    else
      helm template "$release" "$root/$path" --namespace "$namespace" "${api_versions[@]}" \
        "${sso_values[@]}" > "$out/$name-with-sso.yaml"
    fi
    kubeconform_check "$out/$name-with-sso.yaml"
  fi

  # With its backup on: backup.yaml after the factory's defaults, as in the Application, and the
  # service's charts/backup from its values and the same declaration (test/backup/check.sh checks
  # them in depth).
  if [[ -f "$root/values/$name/backup.yaml" ]]; then
    echo "--> $name: with values/$name/backup.yaml, and charts/backup"
    backup_values=(--values "$root/values/$name/values.yaml" --values "$root/values/$name/backup.yaml")
    if [[ -f "$root/test/bootstrap/values/$name.yaml" ]]; then
      backup_values+=(--values "$root/test/bootstrap/values/$name.yaml")
    fi
    if [[ "$(yq '.chart != null' <<<"$app")" == "true" ]]; then
      helm template "$release" "${chart_ref[@]}" --version "$version" "${api_versions[@]}" \
        --namespace "$namespace" "${backup_values[@]}" > "$out/$name-with-backup.yaml"
    else
      helm template "$release" "$root/$path" --namespace "$namespace" "${api_versions[@]}" \
        "${backup_values[@]}" > "$out/$name-with-backup.yaml"
    fi
    # charts/backup reads the service's own values too, for its version (the copy before an upgrade).
    helm template "$release-backup" "$root/charts/backup" --namespace "$namespace" "${backup_values[@]}" \
      --set "service=$name" --set externalSecret=true --set-string "chartVersion=$(yq '.chart.version // ""' <<<"$app")" > "$out/$name-backup.yaml"
    kubeconform_check "$out/$name-with-backup.yaml" "$out/$name-backup.yaml"
  fi

  # An Application that prunes its resources when turned off must hold no data and nothing the
  # cluster shares: only namespaced kinds that keep no state. No volume claim, no CRD (deleting one
  # deletes every resource of its kind), no Namespace, nothing cluster-scoped. A StatefulSet only
  # when its volumes are a cache it deletes with itself (the forge runner's warm runners). A new
  # kind is added here only after checking it fits that rule. Two exceptions: agent-reader's
  # ClusterRole and ClusterRoleBinding, and kubernetes-mcp's binding to that role, which nothing
  # else uses; deleting them is how turning it off revokes the access.
  if [[ "$(yq '.pruneOnDisable == true' <<<"$app")" == "true" ]]; then
    stateful="$(NAME=$name yq -N 'select(.kind != null) | select([.kind] - ["ConfigMap", "CronJob", "Deployment", "Job", "NetworkPolicy", "ResourceQuota", "Role", "RoleBinding", "ScaledJob", "ScaledObject", "Service", "ServiceAccount", "TLSStore", "TriggerAuthentication", "VMPodScrape", "VMRule"] | length > 0) | select(.kind != "StatefulSet" or .spec.persistentVolumeClaimRetentionPolicy.whenDeleted != "Delete") | select(strenv(NAME) != "agent-reader" or (.kind != "ClusterRole" and .kind != "ClusterRoleBinding") or .metadata.name != "agent-reader") | select(strenv(NAME) != "kubernetes-mcp" or .kind != "ClusterRoleBinding" or .metadata.name != "kubernetes-mcp-agent-reader") | .kind + "/" + .metadata.name' "$out/$name.yaml")"
    [[ -z "$stateful" ]] \
      || { echo "FAIL: $name has pruneOnDisable but renders kinds outside the allowed list:" $stateful >&2; exit 1; }
  fi

  # Its ExternalSecrets, for a component that can take its Secrets from a secret store.
  if [[ "$(yq '.externalSecrets == true' <<<"$app")" == "true" ]]; then
    echo "--> $name: charts/component-secrets"
    helm lint --strict "$root/charts/component-secrets" \
      --values "$root/values/$name/external-secrets.yaml" > /dev/null
    helm template "$release-secrets" "$root/charts/component-secrets" --namespace "$namespace" "${api_versions[@]}" \
      --values "$root/values/$name/external-secrets.yaml" > "$out/$name-secrets.yaml"
    [[ "$(yq -N 'select(.kind == "ExternalSecret") | .kind' "$out/$name-secrets.yaml" | wc -l)" -gt 0 ]] \
      || { echo "FAIL: values/$name/external-secrets.yaml renders no ExternalSecret" >&2; exit 1; }
    kubeconform_check "$out/$name-secrets.yaml"
  fi
done

echo "==> agent-reader: read-only RBAC"
# An offline \`kubectl auth can-i\` on the rendered role and bindings (docs/agent-reader.md#tests):
# get, list and watch on what the agents read; nothing on Secrets, no exec, attach, port-forward,
# proxy or token, no write; also for an agent inside the cluster bound through extraSubjects.
python3 "$root/test/bootstrap/agent_reader_rbac.py" --self-test
ar_namespace="$(yq '.applications."agent-reader".namespace' "$root/apps/values.yaml")"
[[ "$(yq '.applications."agent-reader".enabled' "$root/apps/values.yaml")" == "false" ]] \
  || { echo "FAIL: agent-reader must be off by default" >&2; exit 1; }
if yq -e 'select(.kind == "Application" and .metadata.name == "agent-reader")' "$out/apps.yaml" > /dev/null 2>&1; then
  echo "FAIL: agent-reader is rendered while it is off" >&2
  exit 1
fi
yq -o=json -I=0 '.' "$out/agent-reader.yaml" > "$out/agent-reader.json"
python3 "$root/test/bootstrap/agent_reader_rbac.py" "$out/agent-reader.json" "$ar_namespace/agent-reader"
helm template agent-reader "$root/charts/agent-reader" --namespace "$ar_namespace" \
  --set 'extraSubjects[0].name=ops' --set 'extraSubjects[0].namespace=agents' > "$out/agent-reader-subjects.yaml"
kubeconform_check "$out/agent-reader-subjects.yaml"
yq -o=json -I=0 '.' "$out/agent-reader-subjects.yaml" > "$out/agent-reader-subjects.json"
python3 "$root/test/bootstrap/agent_reader_rbac.py" "$out/agent-reader-subjects.json" "$ar_namespace/agent-reader" agents/ops
rm "$out/agent-reader.json" "$out/agent-reader-subjects.json"
# No credential in Git: technocomplex agent-kubeconfig creates the token of the agents outside the
# cluster (docs/agent-reader.md#agents-outside-the-cluster).
if yq -e 'select(.kind == "Secret")' "$out/agent-reader.yaml" > /dev/null 2>&1; then
  echo "FAIL: agent-reader renders a Secret: its token comes from technocomplex agent-kubeconfig" >&2
  exit 1
fi
# Only ServiceAccounts, by a valid name and namespace.
for bad in 'extraSubjects[0].name=ops' 'extraSubjects[0].namespace=agents' \
  'extraSubjects[0].name=Ops,extraSubjects[0].namespace=agents' \
  'extraSubjects[0].name=ops,extraSubjects[0].namespace=agents,extraSubjects[0].kind=Group'; do
  if helm template x "$root/charts/agent-reader" --set "$bad" > /dev/null 2>&1; then
    echo "FAIL: charts/agent-reader accepts the subject $bad" >&2
    exit 1
  fi
done

echo "==> MCP servers"
# docs/mcp-servers.md: each server off by default, alone in its namespace at Pod Security
# restricted, with the NetworkPolicy that lets only the agent gateway's namespace in.
mcp_apps="$(yq '.applications | to_entries | .[] | select(.value.mcpServer == true) | .key' "$root/apps/values.yaml" | xargs)"
[[ "$mcp_apps" == "kubernetes-mcp forge-mcp" ]] \
  || { echo "FAIL: applications marked mcpServer: '$mcp_apps', expected 'kubernetes-mcp forge-mcp'" >&2; exit 1; }
for name in $mcp_apps grafana-mcp; do
  [[ "$(yq ".applications.\"$name\".enabled" "$root/apps/values.yaml")" == "false" ]] \
    || { echo "FAIL: $name must be off by default" >&2; exit 1; }
done
for name in $mcp_apps; do
  [[ "$(yq ".applications.\"$name\".namespaceLabels.\"pod-security.kubernetes.io/enforce\"" "$root/apps/values.yaml")" == "restricted" ]] \
    || { echo "FAIL: $name's namespace does not enforce Pod Security restricted" >&2; exit 1; }
  policy="$(yq -N -o=json -I=0 "select(.metadata.name == \"$name\") | .spec.sources[] | select(.path == \"charts/mcp-network-policy\") | .helm.valuesObject" "$out/apps-all.yaml")"
  [[ "$policy" == '{"clientNamespaces":["agent-gateway"],"clientPodLabels":{}}' ]] \
    || { echo "FAIL: $name: its NetworkPolicy source lets in '$policy', expected the agent gateway's namespace" >&2; exit 1; }
done
# The NetworkPolicy: the client namespaces only, and nobody without one (an empty `from` would let
# every source in).
helm lint --strict "$root/charts/mcp-network-policy" > /dev/null
helm template x "$root/charts/mcp-network-policy" --namespace forge-mcp \
  --set 'clientNamespaces[0]=agent-gateway' > "$out/mcp-network-policy.yaml"
helm template x "$root/charts/mcp-network-policy" --namespace forge-mcp > "$out/mcp-network-policy-none.yaml"
kubeconform_check "$out/mcp-network-policy.yaml" "$out/mcp-network-policy-none.yaml"
[[ "$(yq -o=json -I=0 '.spec' "$out/mcp-network-policy.yaml")" == \
   '{"podSelector":{},"policyTypes":["Ingress"],"ingress":[{"from":[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"agent-gateway"}}}]}]}' ]] \
  || { echo "FAIL: the MCP servers' NetworkPolicy does not let in the client namespace only" >&2; exit 1; }
[[ "$(yq -o=json -I=0 '.spec.ingress' "$out/mcp-network-policy-none.yaml")" == "[]" ]] \
  || { echo "FAIL: with no client namespace, the MCP servers' NetworkPolicy lets something in" >&2; exit 1; }
if helm template x "$root/charts/mcp-network-policy" --set 'clientNamespaces[0]=Not_a_namespace' > /dev/null 2>&1; then
  echo "FAIL: charts/mcp-network-policy accepts a namespace that is not a name" >&2
  exit 1
fi
# With the gateway's pod labels: those pods of those namespaces only, as the root application
# passes them.
helm template root "$root/apps" --namespace argocd --set applications.forge-mcp.enabled=true \
  --set 'mcpServers.clientPodLabels.app\.kubernetes\.io/name=agent-gateway' > "$out/apps-mcp-labels.yaml"
yq "select(.metadata.name == \"forge-mcp\") | .spec.sources[] | select(.path == \"charts/mcp-network-policy\") | .helm.valuesObject" \
  "$out/apps-mcp-labels.yaml" > "$out/mcp-labels-values.yaml"
helm template x "$root/charts/mcp-network-policy" --namespace forge-mcp --values "$out/mcp-labels-values.yaml" \
  > "$out/mcp-network-policy-labels.yaml"
kubeconform_check "$out/mcp-network-policy-labels.yaml"
[[ "$(yq -o=json -I=0 '.spec.ingress' "$out/mcp-network-policy-labels.yaml")" == \
   '[{"from":[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"agent-gateway"}},"podSelector":{"matchLabels":{"app.kubernetes.io/name":"agent-gateway"}}}]}]' ]] \
  || { echo "FAIL: the MCP servers' NetworkPolicy does not keep to the gateway's pod labels" >&2; exit 1; }
rm "$out/apps-mcp-labels.yaml" "$out/mcp-labels-values.yaml"
if helm template x "$root/charts/mcp-network-policy" --set 'clientPodLabels.bad key=x' > /dev/null 2>&1; then
  echo "FAIL: charts/mcp-network-policy accepts a label that is not one" >&2
  exit 1
fi
# A server alone in its namespace; kubernetes-mcp only with agent-reader, whose role it binds.
if helm template root "$root/apps" --namespace argocd --set applications.forge-mcp.enabled=true \
  --set applications.forge-mcp.namespace=monitoring > /dev/null 2>&1; then
  echo "FAIL: an MCP server renders in a namespace it shares" >&2
  exit 1
fi
if helm template root "$root/apps" --namespace argocd --set applications.kubernetes-mcp.enabled=true > /dev/null 2>&1; then
  echo "FAIL: kubernetes-mcp renders without agent-reader" >&2
  exit 1
fi
# kubernetes-mcp reads with its own ServiceAccount and agent-reader's role, nothing more: the same
# offline `kubectl auth can-i` as agent-reader's, on its binding and that role. No other role, no
# Ingress, and the read-only tools only.
km_namespace="$(yq '.applications."kubernetes-mcp".namespace' "$root/apps/values.yaml")"
[[ "$(yq -N 'select(.kind == "ClusterRole" or .kind == "Role" or .kind == "RoleBinding" or .kind == "Ingress" or .kind == "HTTPRoute" or .kind == "Secret") | .kind' "$out/kubernetes-mcp.yaml" | xargs)" == "" ]] \
  || { echo "FAIL: kubernetes-mcp renders a role, an Ingress, a route or a Secret of its own" >&2; exit 1; }
[[ "$(yq -N 'select(.kind == "ClusterRoleBinding") | .roleRef.name' "$out/kubernetes-mcp.yaml" | xargs)" == "agent-reader" ]] \
  || { echo "FAIL: kubernetes-mcp is not bound to agent-reader's role alone" >&2; exit 1; }
cat "$out/agent-reader.yaml" <(echo ---) <(yq 'select(.kind == "ClusterRoleBinding")' "$out/kubernetes-mcp.yaml") \
  | yq -o=json -I=0 '.' > "$out/kubernetes-mcp-rbac.json"
python3 "$root/test/bootstrap/agent_reader_rbac.py" "$out/kubernetes-mcp-rbac.json" "$km_namespace/kubernetes-mcp"
rm "$out/kubernetes-mcp-rbac.json"
yq 'select(.kind == "ConfigMap") | .data["config.toml"]' "$out/kubernetes-mcp.yaml" > "$out/kubernetes-mcp.toml"
for line in 'read_only = true' 'toolsets = ["core"]' 'cluster_auth_mode = "kubeconfig"' 'cluster_provider_strategy = "in-cluster"'; do
  grep -qxF "$line" "$out/kubernetes-mcp.toml" \
    || { echo "FAIL: kubernetes-mcp's configuration lacks: $line" >&2; exit 1; }
done
rm "$out/kubernetes-mcp.toml"
# forge-mcp: no Kubernetes token in its pod, its forge token from its Secret only, and the Host
# names of its Service.
[[ "$(yq -N 'select(.kind == "Deployment") | .spec.template.spec.automountServiceAccountToken' "$out/forge-mcp.yaml")" == "false" ]] \
  || { echo "FAIL: forge-mcp mounts a Kubernetes token" >&2; exit 1; }
[[ "$(yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "FORGEJO_ACCESS_TOKEN") | .valueFrom.secretKeyRef.name' "$out/forge-mcp.yaml")" == "forge-mcp" ]] \
  || { echo "FAIL: forge-mcp does not read its token from the Secret forge-mcp" >&2; exit 1; }
if grep -q -e '--token' "$out/forge-mcp.yaml"; then
  echo "FAIL: forge-mcp passes a token on its command line" >&2
  exit 1
fi
grep -qF -- '--allowed-hosts=forge-mcp,forge-mcp:8080,forge-mcp.forge-mcp,' "$out/forge-mcp.yaml" \
  || { echo "FAIL: forge-mcp does not answer to its Service's names" >&2; exit 1; }
if helm template x "$root/charts/forge-mcp" --set 'extraAllowedHosts[0]=a b' > /dev/null 2>&1; then
  echo "FAIL: charts/forge-mcp accepts a Host name with a space" >&2
  exit 1
fi

echo "==> Single sign-on of Forgejo"
# Forgejo's init container adds the authentication source from forgejo-oidc, with the discovery
# URL expanded by its shell (inside double quotes).
# shellcheck disable=SC2016 # the variable is literal in the rendered script
grep -q -- '--auto-discover-url "${FORGEJO_SSO_DISCOVERY_URL}"' "$out/forgejo-with-sso.yaml" \
  || { echo "FAIL: Forgejo's init script does not add the source with the discovery URL of forgejo-oidc" >&2; exit 1; }
[[ "$(yq -N 'select(.kind == "Deployment") | .spec.template.spec.initContainers[] | select(.name == "configure-gitea") | .env[] | select(.name == "FORGEJO_SSO_DISCOVERY_URL" or .name == "GITEA_OAUTH_KEY_0" or .name == "GITEA_OAUTH_SECRET_0") | .valueFrom.secretKeyRef.name' "$out/forgejo-with-sso.yaml" | sort | uniq -c | xargs)" == "3 forgejo-oidc" ]] \
  || { echo "FAIL: Forgejo's configure-gitea does not read forgejo-oidc" >&2; exit 1; }

echo "==> Pod templates"
python3 "$root/test/lib/pod_rules.py" --self-test
for file in "$out"/*.yaml; do
  yq -o=json -I=0 '.' "$file"
done > "$out/all.json"
python3 "$root/test/lib/pod_rules.py" "$out/all.json"

echo "==> Image versions"
# Every image must carry an explicit tag or digest, never `latest`.
images="$(yq -N '.. | select(has("image")) | .image | select(tag == "!!str")' "$out"/*.yaml | sort -u)"
printf '%s\n' "$images" | sed 's/^/    /'
bad="$(printf '%s\n' "$images" \
  | grep -E -e ':latest(@|$)' -e '^[^@]*/[^/:@]+$' -e '^[^/:@]+$' || true)"
if [[ -n "$bad" ]]; then
  echo "FAIL: images without a pinned version:" >&2
  printf '%s\n' "$bad" >&2
  exit 1
fi

echo "OK: all manifests rendered and valid"
