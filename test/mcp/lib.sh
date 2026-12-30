# shellcheck shell=bash
# shellcheck disable=SC2154 # $root: set by the script that sources this file
# Shared by test/mcp/check.sh and test/mcp/smoke.sh. Sourced with $root set to the repository.

# render_app NAME: the manifests of the Application NAME, as Argo CD renders its first source (the
# chart of apps/values.yaml with values/NAME/values.yaml).
render_app() {
  local name=$1 app repo chart version
  app="$(yq ".applications.\"$name\"" "$root/apps/values.yaml")"
  if [[ "$(yq '.chart != null' <<<"$app")" == "true" ]]; then
    repo="$(yq '.chart.repoURL' <<<"$app")"
    chart="$(yq '.chart.name' <<<"$app")"
    version="$(yq '.chart.version' <<<"$app")"
    # A repoURL without a scheme is an OCI registry (Argo CD's convention).
    if [[ "$repo" == *://* ]]; then
      helm template "$name" "$chart" --repo "$repo" --version "$version" \
        --namespace "$(yq '.namespace' <<<"$app")" --values "$root/values/$name/values.yaml"
    else
      helm template "$name" "oci://$repo/$chart" --version "$version" \
        --namespace "$(yq '.namespace' <<<"$app")" --values "$root/values/$name/values.yaml"
    fi
  else
    helm template "$name" "$root/$(yq '.path' <<<"$app")" \
      --namespace "$(yq '.namespace' <<<"$app")" --values "$root/values/$name/values.yaml"
  fi
}

# The requests below send `Host: $MCP_HOST` when it is set (a server that checks its Host names),
# and `Authorization: $MCP_AUTHORIZATION` when that is set.
mcp_headers() {
  headers=(-H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream')
  [[ -z "${MCP_HOST:-}" ]] || headers+=(-H "Host: $MCP_HOST")
  [[ -z "${MCP_AUTHORIZATION:-}" ]] || headers+=(-H "Authorization: $MCP_AUTHORIZATION")
}

# mcp URL METHOD PARAMS [SESSION]: one JSON-RPC request to a streamable HTTP MCP endpoint, its
# result (or error) object on stdout, whether the server answers in JSON or as an event stream.
mcp() {
  local url=$1 method=$2 params=$3 session=${4:-} headers
  mcp_headers
  [[ -z "$session" ]] || headers+=(-H "Mcp-Session-Id: $session")
  curl -fsS --max-time 30 "${headers[@]}" "$url" \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$method\",\"params\":$params}" \
    | sed -n 's/^data: //; /^{/p' | head -n 1
}

# mcp_session URL: initialize a session, print its id (empty for a stateless server). Fails when
# the server does not answer, so that a caller can wait for it.
mcp_session() {
  local url=$1 response session headers
  mcp_headers
  response="$(curl -fsS --max-time 30 -o /dev/null -D - "${headers[@]}" "$url" \
    -d '{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"0"}}}')" \
    || return 1
  session="$(tr -d '\r' <<<"$response" | sed -n 's/^[Mm]cp-[Ss]ession-[Ii]d: //p')"
  [[ -z "$session" ]] || headers+=(-H "Mcp-Session-Id: $session")
  curl -fsS --max-time 30 -o /dev/null "${headers[@]}" "$url" \
    -d '{"jsonrpc":"2.0","method":"notifications/initialized"}' || return 1
  printf '%s' "$session"
}
