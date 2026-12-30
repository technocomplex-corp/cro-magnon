#!/usr/bin/env bash
# Smoke test of the Kubernetes MCP server (docs/mcp-servers.md#tests), run on pull requests: starts
# the image of the kubernetes-mcp Application in a container, with the configuration its chart
# renders from values/kubernetes-mcp/values.yaml, and checks over MCP that it offers the read-only
# tools only. No cluster: its kubeconfig points at an address where nothing answers, so the tools
# are listed but no call reaches an API server (the forge's MCP server, which needs a Forgejo, is
# run by test/forge/accounts.sh).
#
# Requires: docker, helm, yq (v4), jq, curl.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$(mktemp -d)"
name="kubernetes-mcp-smoke-$$"
trap 'docker rm -f "$name" > /dev/null 2>&1 || true; rm -rf "$out"' EXIT
fail() {
  echo "FAIL: $*" >&2
  docker logs "$name" 2>&1 | tail -20 >&2 || true
  exit 1
}
# shellcheck source=test/mcp/lib.sh
source "$root/test/mcp/lib.sh"

# The tools the agents get, exactly: a new release that adds one fails here, to be reviewed (and
# documented in docs/mcp-servers.md) before it is offered.
expected="api_resources_list events_list namespaces_list nodes_top pods_get pods_list pods_list_in_namespace pods_log pods_top resources_get resources_list"

echo "==> The configuration of the kubernetes-mcp Application"
render_app kubernetes-mcp > "$out/kubernetes-mcp.yaml"
image="$(yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image' "$out/kubernetes-mcp.yaml")"
mkdir "$out/config"
# The rendered configuration, with a kubeconfig instead of the pod's in-cluster identity.
yq 'select(.kind == "ConfigMap") | .data["config.toml"]' "$out/kubernetes-mcp.yaml" \
  | sed 's|^cluster_provider_strategy = .*|kubeconfig = "/etc/kubernetes-mcp-server/kubeconfig"|' \
  > "$out/config/config.toml"
grep -qx 'read_only = true' "$out/config/config.toml" || fail "the rendered configuration is not read-only"
cat > "$out/config/kubeconfig" <<'KUBECONFIG'
apiVersion: v1
kind: Config
clusters: [{name: none, cluster: {server: "https://127.0.0.1:1"}}]
users: [{name: none, user: {token: not-a-token}}]
contexts: [{name: none, context: {cluster: none, user: none}}]
current-context: none
KUBECONFIG
chmod -R a+rX "$out/config"

echo "==> $image"
docker run --detach --name "$name" --read-only --user 65532:65532 --tmpfs /tmp \
  --publish 127.0.0.1::8080 --volume "$out/config:/etc/kubernetes-mcp-server:ro" \
  "$image" --config /etc/kubernetes-mcp-server/config.toml > /dev/null
port="$(docker port "$name" 8080/tcp | head -1 | sed 's/.*://')"
for _ in $(seq 30); do
  curl -fsS -o /dev/null "http://127.0.0.1:$port/healthz" 2> /dev/null && break
  sleep 1
done
curl -fsS -o /dev/null "http://127.0.0.1:$port/healthz" || fail "the server did not start"
url="http://127.0.0.1:$port/mcp"

echo "==> Tools"
session="$(mcp_session "$url")"
tools="$(mcp "$url" tools/list '{}' "$session" | jq -r '.result.tools[].name' | sort | xargs)"
echo "    $tools"
[[ "$tools" == "$expected" ]] || fail "the tools offered are not the read-only ones expected: $expected"
[[ "$(mcp "$url" tools/list '{}' "$session" | jq '[.result.tools[] | select(.annotations.readOnlyHint != true)] | length')" == 0 ]] \
  || fail "a tool offered is not annotated read-only"
for tool in pods_exec pods_run pods_delete resources_create_or_update resources_delete resources_scale configuration_view; do
  answer="$(mcp "$url" tools/call "{\"name\":\"$tool\",\"arguments\":{}}" "$session")"
  [[ "$(jq -r '.error.message // ""' <<<"$answer")" == *"unknown tool"* ]] \
    || fail "$tool is not refused as an unknown tool: $answer"
done

echo "OK: the Kubernetes MCP server offers the read-only tools only"
