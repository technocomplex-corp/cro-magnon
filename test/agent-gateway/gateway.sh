#!/usr/bin/env bash
# The agent gateway's test (docs/agent-gateway.md#tests): agentgateway's own binary, with the
# configuration that charts/agent-gateway renders, in front of a small fake MCP server, and the
# chart's JWKS fetcher against a fake API server. Checks deny by default, an allowed tool, refused
# tokens, a rotation of the cluster's keys and the audit log. Nothing runs on a cluster.
#
# Requires: helm, yq (v4), python3, openssl, and agentgateway's binary (AGENTGATEWAY, default
# `agentgateway` on the PATH), at the version of the chart's image (checked).
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
here="$root/test/agent-gateway"
chart="$root/charts/agent-gateway"
agentgateway="${AGENTGATEWAY:-agentgateway}"
work="$(mktemp -d)"
pids=()
cleanup() {
  for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null || true; done
  wait 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

port_gateway=18900 port_mcp=18901 port_api=18902 port_stats=18920 port_ready=18921
issuer="$(yq '.auth.issuer' "$chart/values.yaml")"

echo "==> agentgateway's version"
# The chart's image tag, without a digest Renovate may add.
want="$(yq '.image.tag' "$chart/values.yaml")"
want="${want%%@*}"
have="v$("$agentgateway" --version | python3 -c 'import json, sys; print(json.load(sys.stdin)["version"])')"
[[ "$have" == "$want" ]] \
  || { echo "FAIL: agentgateway $have, the chart pins $want: bump AGENTGATEWAY_VERSION and its checksum in .forgejo/workflows/agent-gateway.yaml" >&2; exit 1; }
echo "    $have"

echo "==> Keys, certificate and fakes"
mkdir -p "$work/keys/forged" "$work/jwks"
for key in key1 key2 key3 other forged/key1; do
  openssl genrsa -out "$work/keys/$key.pem" 2048 2>/dev/null
done
python3 "$here/tokens.py" jwks "$work/keys/key1.pem" "$work/api-jwks.json"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$work/api.key" -out "$work/api.crt" -days 1 \
  -subj /CN=localhost -addext subjectAltName=IP:127.0.0.1 2>/dev/null
python3 -c 'import secrets; print(secrets.token_hex(16))' > "$work/api-token"
: > "$work/calls"
python3 "$here/fake_api.py" --port "$port_api" --cert "$work/api.crt" --key "$work/api.key" \
  --issuer "$issuer" --jwks "$work/api-jwks.json" --token "$(cat "$work/api-token")" &
pids+=($!)
python3 "$here/fake_mcp.py" --port "$port_mcp" --calls "$work/calls" &
pids+=($!)
python3 - "$port_api" "$port_mcp" <<'EOF'
import socket, sys, time
for port in sys.argv[1:]:
    deadline = time.time() + 15
    while socket.socket().connect_ex(("127.0.0.1", int(port))) != 0:
        if time.time() > deadline:
            sys.exit(f"FAIL: nothing listens on port {port}")
        time.sleep(0.2)
EOF

# The chart's JWKS fetcher, from the rendered ConfigMap, against the fake API server.
helm template agent-gateway "$chart" --namespace agent-gateway \
  | yq 'select(.kind == "ConfigMap") | .data."fetch_jwks.py"' > "$work/fetch_jwks.py"
export JWKS_API_URL="https://127.0.0.1:$port_api" JWKS_TOKEN_FILE="$work/api-token" JWKS_CA_FILE="$work/api.crt"

echo "==> JWKS fetcher"
if python3 "$work/fetch_jwks.py" once https://issuer.example.com "$work/wrong-issuer.json" 2> "$work/fetcher.err"; then
  echo "FAIL: the JWKS fetcher accepts a cluster whose issuer is not auth.issuer" >&2
  exit 1
fi
if ! grep -q 'set auth.issuer' "$work/fetcher.err" || [[ -e "$work/wrong-issuer.json" ]]; then
  echo "FAIL: the JWKS fetcher does not explain a wrong issuer, or wrote keys" >&2
  cat "$work/fetcher.err" >&2
  exit 1
fi
if JWKS_TOKEN_FILE="$work/api.crt" python3 "$work/fetch_jwks.py" once "$issuer" "$work/no-token.json" 2>/dev/null; then
  echo "FAIL: the JWKS fetcher succeeds without the API server's consent" >&2
  exit 1
fi
python3 "$work/fetch_jwks.py" once "$issuer" "$work/jwks/jwks.json"
cmp -s <(python3 -c 'import json, sys; print(json.dumps(json.load(open(sys.argv[1])), sort_keys=True))' "$work/api-jwks.json") \
  <(python3 -c 'import json, sys; print(json.dumps(json.load(open(sys.argv[1])), sort_keys=True))' "$work/jwks/jwks.json") \
  || { echo "FAIL: the JWKS fetcher did not copy the cluster's keys" >&2; exit 1; }
echo "    ok"

# The gateway's configuration as the chart renders it, with the test's paths and local ports.
render() {
  helm template agent-gateway "$chart" --namespace agent-gateway --set "port=$port_gateway" \
    --set "backends.fake.url=http://127.0.0.1:$port_mcp/mcp" "$@" \
    | yq 'select(.kind == "ConfigMap") | .data."config.yaml"' \
    | JWKS="$work/jwks/jwks.json" STATS="127.0.0.1:$port_stats" READY="127.0.0.1:$port_ready" \
      yq '.mcp.policies.jwtAuth.jwks.file = strenv(JWKS) | .config.statsAddr = strenv(STATS) | .config.readinessAddr = strenv(READY)'
}

gateway_pid=""
start_gateway() {
  "$agentgateway" -f "$1" >> "$work/gateway.log" 2>&1 &
  gateway_pid=$!
  pids+=("$gateway_pid")
  python3 - "$port_ready" <<'EOF'
import sys, time, urllib.request
deadline = time.time() + 30
while True:
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/healthz/ready", timeout=2) as response:
            if response.status == 200:
                break
    except OSError:
        pass
    if time.time() > deadline:
        sys.exit("FAIL: agentgateway is not ready")
    time.sleep(0.3)
EOF
}
stop_gateway() {
  kill "$gateway_pid"
  wait "$gateway_pid" 2>/dev/null || true
}

checks=(--url "http://127.0.0.1:$port_gateway/mcp" --issuer "$issuer" --keys "$work/keys" --calls "$work/calls" --log "$work/gateway.log")
status=0
run() {
  echo "==> Scenario $*"
  python3 "$here/gateway_test.py" "$@" "${checks[@]}" || status=1
}

render --set 'access[0].serviceAccount.namespace=agents' --set 'access[0].serviceAccount.name=ops' \
  --set 'access[0].backend=fake' --set "access[0].url=http://127.0.0.1:$port_mcp/mcp" \
  --set 'access[0].tools={echo,add}' > "$work/config-rules.yaml"
start_gateway "$work/config-rules.yaml"
run rules

# The sidecar refreshes the keys; the cluster rotates them, twice: each replacement of the file
# must reach the gateway, not only the first.
JWKS_REFRESH_SECONDS=1 python3 "$work/fetch_jwks.py" loop "$issuer" "$work/jwks/jwks.json" &
pids+=($!)
python3 "$here/tokens.py" jwks "$work/keys/key2.pem" "$work/api-jwks.json"
run rotated --new key2.pem --old key1.pem
python3 "$here/tokens.py" jwks "$work/keys/key3.pem" "$work/api-jwks.json"
run rotated --new key3.pem --old key2.pem
stop_gateway

render > "$work/config-no-rules.yaml"
start_gateway "$work/config-no-rules.yaml"
run no-rules
stop_gateway

run audit

if [[ "$status" != 0 ]]; then
  echo "--- gateway log" >&2
  tail -n 40 "$work/gateway.log" >&2
  exit 1
fi
echo "OK: the agent gateway denies by default, allows only its rules and refuses bad tokens"
