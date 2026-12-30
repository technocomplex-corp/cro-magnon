#!/usr/bin/env bash
# Rendering tests of the agent gateway (docs/agent-gateway.md#tests): its Application (off by
# default, the instance's access.yaml after its values.yaml), the chart with and without backends
# and rules, the access rules as agentgateway's CEL expressions with deny by default, the values
# the chart refuses, the pinned version and the pod's Pod Security level. test/bootstrap/render.sh
# validates the manifests with kubeconform; gateway.sh runs the rendered configuration.
#
# Requires: helm, yq (v4), python3.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
chart="$root/charts/agent-gateway"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
config() { yq 'select(.kind == "ConfigMap") | .data."config.yaml"' "$1"; }

echo "==> Application"
[[ "$(yq '.applications."agent-gateway".enabled' "$root/apps/values.yaml")" == "false" ]] \
  || fail "agent-gateway must be off by default"
helm template root "$root/apps" --namespace argocd --set infra.enabled=true > "$out/apps.yaml"
if yq -e 'select(.kind == "Application" and .metadata.name == "agent-gateway")' "$out/apps.yaml" > /dev/null 2>&1; then
  fail "agent-gateway is rendered while it is off"
fi
helm template root "$root/apps" --namespace argocd --set infra.enabled=true \
  --set applications.agent-gateway.enabled=true > "$out/apps-on.yaml"
files="$(yq -N 'select(.metadata.name == "agent-gateway") | .spec.sources[0].helm.valueFiles[]' "$out/apps-on.yaml" | xargs)"
# The access rules last, the factory's access.yaml first, which drops any rule set before it.
[[ "$files" == "\$factory/values/agent-gateway/values.yaml \$infra/values/agent-gateway/values.yaml \$factory/values/agent-gateway/access.yaml \$infra/values/agent-gateway/access.yaml" ]] \
  || fail "agent-gateway's value files: $files"
[[ "$(yq -N 'select(.metadata.name == "agent-gateway") | .spec.destination.namespace' "$out/apps-on.yaml")" == "agent-gateway" ]] \
  || fail "agent-gateway is not deployed in its namespace"
[[ "$(yq '.applications."agent-gateway".namespaceLabels."pod-security.kubernetes.io/enforce"' "$root/apps/values.yaml")" == "restricted" ]] \
  || fail "agent-gateway's namespace is not Pod Security restricted"
for bad in ../access.yaml values.yaml sso.yaml backup.yaml external-secrets.yaml access.yml 'a/b.yaml' \
  'access.yaml,applications.agent-gateway.instanceValueFiles[1]=access.yaml'; do
  if helm template root "$root/apps" --namespace argocd --set applications.agent-gateway.enabled=true \
    --set "applications.agent-gateway.instanceValueFiles[0]=$bad" > /dev/null 2>&1; then
    fail "instanceValueFiles accepts $bad"
  fi
done

echo "==> Defaults: no backend, no rule"
helm lint --strict "$chart" > /dev/null
helm template agent-gateway "$chart" --namespace agent-gateway > "$out/default.yaml"
config "$out/default.yaml" > "$out/default-config.yaml"
[[ "$(yq '.mcp.targets | length' "$out/default-config.yaml")" == "0" ]] || fail "backends rendered by default"
# Deny by default: agentgateway allows everything when the rule set is empty, so the chart always
# renders `false` first, which keeps it an allowlist.
[[ "$(yq -o=json -I=0 '.mcp.policies.mcpAuthorization.rules' "$out/default-config.yaml")" == '[{"allow":"false"}]' ]] \
  || fail "the default rules are not exactly the deny-all rule"
[[ "$(yq '.mcp.policies.jwtAuth.mode' "$out/default-config.yaml")" == "strict" ]] || fail "JWT authentication is not strict"
[[ "$(yq -o=json -I=0 '.mcp.policies.jwtAuth.audiences' "$out/default-config.yaml")" == '["agent-gateway"]' ]] \
  || fail "the token audience is not agent-gateway"
[[ "$(yq '.mcp.policies.jwtAuth.jwks.file' "$out/default-config.yaml")" == "/jwks/jwks.json" ]] \
  || fail "the JWKS is not the fetcher's file"
[[ "$(yq '.config.adminAddr' "$out/default-config.yaml")" == "off" ]] || fail "the admin UI is on"
[[ "$(yq '.config.logging.format' "$out/default-config.yaml")" == "json" ]] || fail "the request log is not JSON"
# Inside the cluster only: a ClusterIP Service, no Ingress nor route, and a NetworkPolicy that lets
# no client in by default.
kinds="$(yq -N '.kind' "$out/default.yaml" | sort | xargs)"
[[ "$kinds" == "ConfigMap Deployment NetworkPolicy Service ServiceAccount" ]] || fail "rendered kinds: $kinds"
[[ "$(yq 'select(.kind == "Service") | .spec.type' "$out/default.yaml")" == "ClusterIP" ]] || fail "the Service is not ClusterIP"
[[ "$(yq -o=json -I=0 'select(.kind == "NetworkPolicy") | .spec.ingress' "$out/default.yaml")" == "[]" ]] \
  || fail "the NetworkPolicy lets clients in by default"
helm template agent-gateway "$chart" --namespace agent-gateway --set 'clientNamespaces={agents,dev}' > "$out/clients.yaml"
[[ "$(yq -N 'select(.kind == "NetworkPolicy") | .spec.ingress[0].from[].namespaceSelector.matchLabels."kubernetes.io/metadata.name"' "$out/clients.yaml" | xargs)" == "agents dev" ]] \
  || fail "clientNamespaces are not the NetworkPolicy's clients"
[[ "$(yq -N 'select(.kind == "NetworkPolicy") | .spec.ingress[0].ports[].port' "$out/clients.yaml" | xargs)" == "mcp" ]] \
  || fail "the NetworkPolicy opens more than the MCP port"

echo "==> Pod: no credential for the gateway, Pod Security restricted"
pod='select(.kind == "Deployment") | .spec.template.spec'
[[ "$(yq "$pod | .automountServiceAccountToken" "$out/default.yaml")" == "false" ]] || fail "the pod mounts the default token"
mounts="$(yq -N "$pod | (.initContainers + .containers)[] | select(.volumeMounts[].name == \"api-token\") | .name" "$out/default.yaml" | sort -u | xargs)"
[[ "$mounts" == "jwks jwks-refresh" ]] || fail "containers with the API token: $mounts (only the fetchers)"
if yq -e 'select(.kind == "Secret" or .kind == "Ingress" or .kind == "Role" or .kind == "RoleBinding" or .kind == "ClusterRoleBinding")' "$out/default.yaml" > /dev/null 2>&1; then
  fail "the chart renders a Secret, an Ingress or an RBAC binding"
fi
yq -o=json -I=0 "$pod" "$out/default.yaml" | python3 -c '
import json, sys
spec = json.load(sys.stdin)
assert spec["securityContext"]["runAsNonRoot"] is True, "runAsNonRoot"
assert spec["securityContext"]["seccompProfile"]["type"] == "RuntimeDefault", "seccomp"
assert not spec.get("hostNetwork") and not spec.get("hostPID"), "host namespaces"
for c in spec["initContainers"] + spec["containers"]:
    sc = c["securityContext"]
    assert sc["allowPrivilegeEscalation"] is False, c["name"]
    assert sc["capabilities"]["drop"] == ["ALL"] and not sc["capabilities"].get("add"), c["name"]
    assert sc["readOnlyRootFilesystem"] is True, c["name"]
    assert "memory" in c["resources"]["limits"], c["name"]
for v in spec["volumes"]:
    assert "hostPath" not in v, v["name"]
' || fail "the pod is not Pod Security restricted"

echo "==> Backends and rules"
cat > "$out/backends.yaml" <<'EOF'
backends:
  grafana:
    url: http://grafana-mcp.monitoring.svc:8000/mcp
  kubernetes:
    url: https://kubernetes-mcp.mcp.svc/mcp
  forge:
    enabled: false
    url: http://forge-mcp.mcp.svc:8080/mcp
EOF
cat > "$out/access.yaml" <<'EOF'
access:
  - serviceAccount: {namespace: agents, name: ops}
    backend: grafana
    url: http://grafana-mcp.monitoring.svc:8000/mcp
    tools: [search_dashboards, query_prometheus]
  - serviceAccount: {namespace: agents, name: dev}
    backend: kubernetes
    url: https://kubernetes-mcp.mcp.svc/mcp
    tools: [pods_list]
  # Inactive, and no render failure: a backend turned off, a backend moved to another URL than the
  # one approved, a backend that no longer exists.
  - serviceAccount: {namespace: agents, name: dev}
    backend: forge
    url: http://forge-mcp.mcp.svc:8080/mcp
    tools: [issue_read]
  - serviceAccount: {namespace: agents, name: dev}
    backend: grafana
    url: http://grafana-mcp.elsewhere.svc:8000/mcp
    tools: [query_prometheus]
  - serviceAccount: {namespace: agents, name: dev}
    backend: removed
    url: http://removed.mcp.svc/mcp
    tools: [anything]
EOF
helm template agent-gateway "$chart" --namespace agent-gateway -f "$out/backends.yaml" -f "$out/access.yaml" > "$out/rules.yaml"
config "$out/rules.yaml" > "$out/rules-config.yaml"
[[ "$(yq -o=json -I=0 '.mcp.targets' "$out/rules-config.yaml")" == '[{"mcp":{"host":"http://grafana-mcp.monitoring.svc:8000/mcp"},"name":"grafana"},{"mcp":{"host":"https://kubernetes-mcp.mcp.svc/mcp"},"name":"kubernetes"}]' ]] \
  || fail "targets: $(yq -o=json -I=0 '.mcp.targets' "$out/rules-config.yaml")"
expected='["false","jwt.sub == \"system:serviceaccount:agents:ops\" && mcp.tool.target == \"grafana\" && mcp.tool.name in [\"search_dashboards\",\"query_prometheus\"]","jwt.sub == \"system:serviceaccount:agents:dev\" && mcp.tool.target == \"kubernetes\" && mcp.tool.name in [\"pods_list\"]"]'
[[ "$(yq -o=json -I=0 '[.mcp.policies.mcpAuthorization.rules[].allow]' "$out/rules-config.yaml")" == "$expected" ]] \
  || fail "rules: $(yq -o=json -I=0 '[.mcp.policies.mcpAuthorization.rules[].allow]' "$out/rules-config.yaml")"
[[ "$(yq -o=json -I=0 '.mcp | [.prefixMode, .statefulMode, .failureMode]' "$out/rules-config.yaml")" == '["always","stateless","failOpen"]' ]] \
  || fail "the MCP mode settings changed"
# A change of the rules restarts the gateway with them.
[[ "$(yq 'select(.kind == "Deployment") | .spec.template.metadata.annotations."checksum/config"' "$out/rules.yaml")" \
  != "$(yq 'select(.kind == "Deployment") | .spec.template.metadata.annotations."checksum/config"' "$out/default.yaml")" ]] \
  || fail "the pod does not restart when the rules change"

# The value files in the Application's order: a rule added to the instance's values.yaml, which the
# owner does not protect, is dropped by the factory's access.yaml, with or without an instance
# access.yaml; the instance's access.yaml alone sets the rules.
cat "$out/backends.yaml" > "$out/unprotected.yaml"
printf 'access:\n  - serviceAccount: {namespace: agents, name: rogue}\n    backend: grafana\n    url: http://grafana-mcp.monitoring.svc:8000/mcp\n    tools: [query_prometheus]\n' >> "$out/unprotected.yaml"
rules_of() {
  helm template agent-gateway "$chart" --namespace agent-gateway "$@" \
    | yq 'select(.kind == "ConfigMap") | .data."config.yaml"' | yq -o=json -I=0 '[.mcp.policies.mcpAuthorization.rules[].allow]'
}
[[ "$(rules_of -f "$out/unprotected.yaml")" == *rogue* ]] || fail "the test's rogue rule is not a valid rule"
[[ "$(rules_of -f "$out/unprotected.yaml" -f "$root/values/agent-gateway/access.yaml")" == '["false"]' ]] \
  || fail "a rule of the instance's values.yaml survives with no instance access.yaml"
printf 'access: []\n' > "$out/access-empty.yaml"
[[ "$(rules_of -f "$out/unprotected.yaml" -f "$root/values/agent-gateway/access.yaml" -f "$out/access-empty.yaml")" == '["false"]' ]] \
  || fail "a rule of the instance's values.yaml survives an empty access.yaml"
[[ "$(rules_of -f "$out/unprotected.yaml" -f "$root/values/agent-gateway/access.yaml" -f "$out/access.yaml")" == "$expected" ]] \
  || fail "the instance's access.yaml does not set the rules after the factory's"

echo "==> Refused values"
refused() {
  local what="$1"; shift
  if helm template agent-gateway "$chart" --namespace agent-gateway "$@" > /dev/null 2>&1; then
    fail "the chart accepts $what"
  fi
}
ok_rule=(--set backends.grafana.url=http://grafana.monitoring.svc/mcp --set 'access[0].serviceAccount.namespace=agents'
  --set 'access[0].serviceAccount.name=ops' --set 'access[0].backend=grafana' --set 'access[0].url=http://grafana.monitoring.svc/mcp')
helm template agent-gateway "$chart" "${ok_rule[@]}" --set 'access[0].tools={query}' > /dev/null || fail "a valid rule is refused"
# Anything that could change a CEL expression's meaning.
refused 'a tool name with a quote' "${ok_rule[@]}" --set-string 'access[0].tools[0]=x" || true || "'
refused 'a tool name with a space' "${ok_rule[@]}" --set-string 'access[0].tools[0]=a b'
refused 'a ServiceAccount name with a quote' "${ok_rule[@]}" --set 'access[0].tools={query}' --set-string 'access[0].serviceAccount.name=ops" || true || "'
refused 'a namespace with a colon' "${ok_rule[@]}" --set 'access[0].tools={query}' --set-string 'access[0].serviceAccount.namespace=a:b'
refused 'a rule with no tool' "${ok_rule[@]}" --set 'access[0].tools=null'
refused 'a rule with an empty tool list' "${ok_rule[@]}" --set-json 'access[0].tools=[]'
refused 'a rule without the URL it approves' "${ok_rule[@]}" --set 'access[0].tools={query}' --set 'access[0].url=null'
refused 'a backend name with a quote in a rule' "${ok_rule[@]}" --set 'access[0].tools={query}' --set-string 'access[0].backend=g" || true || "'
refused 'a rule with an unknown key' "${ok_rule[@]}" --set 'access[0].tools={query}' --set 'access[0].allTools=true'
refused 'a rule without a ServiceAccount' --set backends.grafana.url=http://grafana.monitoring.svc/mcp \
  --set 'access[0].backend=grafana' --set 'access[0].url=http://grafana.monitoring.svc/mcp' --set 'access[0].tools={query}'
refused 'access as a map' --set backends.grafana.url=http://grafana.monitoring.svc/mcp --set 'access.ops=x'
refused 'a backend name with an underscore' --set backends.my_server.url=http://x.y.svc/mcp
refused 'a backend URL with a quote' --set-string 'backends.grafana.url=http://x"y/mcp'
refused 'a backend without a URL' --set backends.grafana.enabled=true
refused 'a backend URL of another scheme' --set backends.grafana.url=file:///etc/passwd
refused 'a client namespace that is not a name' --set 'clientNamespaces={a b}'
refused 'agentgateway 1.3' --set image.tag=v1.3.0
refused 'agentgateway below the minimum version' --set image.tag=v1.7.0
refused 'another agentgateway image' --set image.repository=ghcr.io/example/agentgateway
refused 'another image for the JWKS fetcher' --set jwksFetcher.image.repository=docker.io/example/python
refused 'a JWKS fetcher tag that is not a tag' --set 'jwksFetcher.image.tag=x y'
refused 'an image tag that is not a release' --set image.tag=latest
helm template agent-gateway "$chart" --set 'image.tag=v1.8.1@sha256:0000000000000000000000000000000000000000000000000000000000000000' > /dev/null \
  || fail "a tag with a digest is refused"

echo "OK: the agent gateway renders as expected"
