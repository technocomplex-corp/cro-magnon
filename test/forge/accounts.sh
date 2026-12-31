#!/usr/bin/env bash
# Permission tests of the forge's accounts and protections (docs/forge.md#tests), run on pull
# requests: starts a throwaway Forgejo in a container, with the forge package's image and the
# settings of values/forgejo/values.yaml, then runs test/forge/accounts_test.py against it with the
# configuration the forge-config chart renders from its default values. Nothing runs on a cluster.
#
# Requires: docker, helm, yq (v4), jq, python3, git, curl, openssl.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$(mktemp -d)"
name="forge-accounts-test-$$"
trap 'docker rm -f "$name" "$name-mcp" > /dev/null 2>&1 || true; docker network rm "$name" > /dev/null 2>&1 || true; rm -rf "$out"' EXIT

# The Forgejo version of the package (test/forge/check.sh checks that they agree).
image="code.forgejo.org/forgejo/forgejo:$(yq '.image.tag' "$root/values/forgejo/values.yaml")"

echo "==> The configuration of the forge-config chart"
helm template forge-config "$root/charts/forge-config" --namespace forgejo \
  --show-only templates/configmap.yaml | yq '.data["config.json"]' > "$out/config.json"

echo "==> A throwaway Forgejo ($image)"
# Every setting of the package's app.ini (gitea.config), as Forgejo's environment variables: the
# ones that matter here are the forks' repository limit, no registration and private repositories.
env_args=()
# shellcheck disable=SC2016 # $s is a yq variable
while IFS=$'\t' read -r section key value; do
  env_args+=(--env "FORGEJO__${section//./_0X2E_}__${key}=${value}")
done < <(yq -r '.gitea.config | to_entries | .[] | .key as $s | .value | to_entries | .[] | [$s, .key, .value] | @tsv' \
  "$root/values/forgejo/values.yaml")
docker run --detach --name "$name" --publish 127.0.0.1::3000 \
  "${env_args[@]}" \
  --env FORGEJO__security__INSTALL_LOCK=true \
  --env FORGEJO__server__ROOT_URL=http://127.0.0.1:3000/ \
  --env FORGEJO__log__LEVEL=Warn \
  "$image" > /dev/null
port="$(docker port "$name" 3000/tcp | head -1 | sed 's/.*://')"
url="http://127.0.0.1:$port"
for _ in $(seq 60); do
  curl -fsS -o /dev/null "$url/api/healthz" 2> /dev/null && break
  sleep 2
done
curl -fsS -o /dev/null "$url/api/healthz" || { docker logs "$name" >&2; echo "FAIL: Forgejo did not start" >&2; exit 1; }
# shellcheck disable=SC2016 # expanded in the container
grep -q ALLOW_FORK_WITHOUT_MAXIMUM_LIMIT <(docker exec "$name" sh -c 'cat "$GITEA_APP_INI"') \
  || { echo "FAIL: the settings of values/forgejo/values.yaml did not reach app.ini" >&2; exit 1; }

admin_password="$(openssl rand -hex 16)"
docker exec "$name" gitea admin user create --admin --username forge-admin \
  --password "$admin_password" --email forge-admin@example.com --must-change-password=false > /dev/null

echo "==> Permission tests"
FORGE_URL="$url" FORGEJO_ADMIN_USERNAME=forge-admin FORGEJO_ADMIN_PASSWORD="$admin_password" \
  FORGE_MCP_TOKEN_FILE="$out/forge-mcp-token" python3 "$root/test/forge/accounts_test.py" "$out/config.json" \
  || { echo "==> Forgejo's log" >&2; docker logs --tail 80 "$name" >&2; exit 1; }

echo "==> The publication's Authorized Integration, as technocomplex forge-accounts creates it"
# The same arguments (scripts/forge/publish-integration-args.sh) and the same command, in the
# throwaway Forgejo: Forgejo itself validates the scope, the claims and the repository access
# (#139: a repository-specific integration cannot have write:package). The test repository `app`
# stands for the factory's.
org="$(jq -r '.organization.name' "$out/config.json")"
release="$(jq -r '.accounts.release.username' "$out/config.json")"
printed="$("$root/scripts/forge/publish-integration-args.sh" "$org" app "$release")" \
  || { echo "FAIL: publish-integration-args.sh failed" >&2; exit 1; }
mapfile -t integration_args <<<"$printed"
if ! docker exec "$name" forgejo admin user create-authorized-integration "${integration_args[@]}" \
  > "$out/integration.json" 2> "$out/integration.log"; then
  echo "FAIL: Forgejo refused the publication's Authorized Integration: $(cat "$out/integration.log")" >&2
  exit 1
fi
audience="$(jq -r '.audience // ""' "$out/integration.json")"
[[ "$audience" =~ ^[A-Za-z0-9:._-]+$ ]] || { echo "FAIL: no audience: $(cat "$out/integration.json")" >&2; exit 1; }
[[ "$(jq '.claim_rules | length' "$out/integration.json")" == 4 ]] \
  || { echo "FAIL: the integration does not have its four claim rules: $(cat "$out/integration.json")" >&2; exit 1; }
echo "OK: Forgejo creates the publication's Authorized Integration (audience $audience)"

echo "==> A publication, as the images workflow makes it (scripts/ci/publish-image.sh)"
# For real against this Forgejo, whose public address (ROOT_URL, http://127.0.0.1:3000/) the job
# cannot reach, as a forge behind Cloudflare Access (#141): the ID token, the registry's token and
# the push must all go through FORGE_URL. A fake ID token endpoint stands in for Forgejo's (only an
# Actions job gets one): it hands out a release token with write:package, which the registry reads
# from the same Basic password as an ID token.
publish_token="$(curl -fsS -u "forge-admin:$admin_password" -H 'Content-Type: application/json' \
  -d '{"name":"publish-test","scopes":["write:package"]}' "$url/api/v1/users/$release/tokens" | jq -r '.sha1')"
mkdir -p "$out/publish/images/tool"
printf 'FROM scratch\nCOPY marker /marker\n' > "$out/publish/images/tool/Dockerfile"
date +%s > "$out/publish/marker"
cat > "$out/fake-oidc.py" <<'PY'
import http.server, json, os, sys
TOKEN = os.environ["PUBLISH_TEST_TOKEN"]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        ok = self.headers.get("Authorization") == "bearer request-token" and "audience=test-audience" in self.path
        body = json.dumps({"value": TOKEN} if ok else {"message": "refused"}).encode()
        self.send_response(200 if ok else 401); self.send_header("Content-Length", str(len(body))); self.end_headers()
        self.wfile.write(body)
server = http.server.HTTPServer(("127.0.0.1", 0), H)
print(server.server_port, flush=True)
server.serve_forever()
PY
PUBLISH_TEST_TOKEN="$publish_token" python3 "$out/fake-oidc.py" > "$out/fake-oidc.port" &
fake_oidc=$!
trap 'kill "$fake_oidc" 2>/dev/null || true; docker rm -f "$name" "$name-mcp" > /dev/null 2>&1 || true; docker network rm "$name" > /dev/null 2>&1 || true; rm -rf "$out"' EXIT
for _ in $(seq 50); do [[ -s "$out/fake-oidc.port" ]] && break; sleep 0.1; done
[[ -s "$out/fake-oidc.port" ]] || { echo "FAIL: the fake ID token endpoint did not start" >&2; exit 1; }
publish() {
  (cd "$out/publish" && FORGE_URL="$url" OIDC_URL="http://127.0.0.1:$(cat "$out/fake-oidc.port")" REGISTRY_OWNER="$org" \
    PUBLISH_AUDIENCE=test-audience ACTIONS_ID_TOKEN_REQUEST_TOKEN=request-token \
    ACTIONS_ID_TOKEN_REQUEST_URL="https://forge.example.com/api/actions/_apis/pipelines/workflows/1/idtoken?api-version=2.0" \
    "$root/scripts/ci/publish-image.sh" images/tool 1.0.0)
}
publish > "$out/publish.log" 2>&1 || { cat "$out/publish.log" >&2; echo "FAIL: the publication failed" >&2; exit 1; }
status="$(curl -sS -o /dev/null -w '%{http_code}' -u "forge-admin:$admin_password" "$url/api/v1/packages/$org/container/tool/1.0.0")"
[[ "$status" == 200 ]] || { cat "$out/publish.log" >&2; echo "FAIL: the image is not a package of $org (HTTP $status)" >&2; exit 1; }
publish > "$out/publish2.log" 2>&1 || { cat "$out/publish2.log" >&2; echo "FAIL: the second publication failed" >&2; exit 1; }
grep -q 'already published' "$out/publish2.log" || { echo "FAIL: a published tag was pushed again: $(cat "$out/publish2.log")" >&2; exit 1; }
kill "$fake_oidc"
echo "OK: the images workflow's publication pushes through Forgejo's own address, once per tag"

echo "==> The forge's MCP server, with the token of forge-mcp (docs/mcp-servers.md#tests)"
# The image and arguments that charts/forge-mcp renders, with this Forgejo's URL, on a network
# shared with it. Requests carry the Host name of its Service, which the server checks.
# shellcheck source=/dev/null # test/mcp/check.sh lints it
source "$root/test/mcp/lib.sh"
mcp_fail() {
  echo "FAIL: forge-mcp: $*" >&2
  docker logs "$name-mcp" 2>&1 | tail -20 >&2 || true
  exit 1
}
render_app forge-mcp > "$out/forge-mcp.yaml"
mcp_image="$(yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image' "$out/forge-mcp.yaml")"
mapfile -t mcp_args < <(yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[0].args[]' "$out/forge-mcp.yaml" \
  | sed "s|^--url=.*|--url=http://$name:3000|")
mcp_port="$(yq -N 'select(.kind == "Service") | .spec.ports[0].port' "$out/forge-mcp.yaml")"
docker network create "$name" > /dev/null
docker network connect "$name" "$name"
# The token through the environment of docker run only, never on a command line.
FORGEJO_ACCESS_TOKEN="$(cat "$out/forge-mcp-token")" docker run --detach --name "$name-mcp" --network "$name" \
  --read-only --tmpfs /tmp --user 65532:65532 --env FORGEJO_ACCESS_TOKEN \
  --publish "127.0.0.1::$mcp_port" "$mcp_image" "${mcp_args[@]}" > /dev/null
port="$(docker port "$name-mcp" "$mcp_port/tcp" | head -1 | sed 's/.*://')"
mcp_url="http://127.0.0.1:$port/mcp"
export MCP_HOST="forge-mcp.forge-mcp.svc:$mcp_port"
# It listens once it has reached Forgejo.
started=''
for _ in $(seq 30); do
  if session="$(mcp_session "$mcp_url" 2> /dev/null)"; then started=1; break; fi
  sleep 1
done
[[ -n "$started" ]] || mcp_fail "the server does not answer"
org="$(jq -r '.organization.name' "$out/config.json")"
account="$(jq -r '.accounts["forge-mcp"].username' "$out/config.json")"
call() { # TOOL ARGUMENTS: the tool's result object
  mcp "$mcp_url" tools/call "{\"name\":\"$1\",\"arguments\":$2}" "$session" | jq -c '.result // .error'
}
tools="$(mcp "$mcp_url" tools/list '{}' "$session" | jq -r '.result.tools[].name')"
echo "    $(wc -l <<<"$tools") tools"
for tool in get_my_user_info list_repo_issues get_pull_request_diff get_action_job_logs; do
  grep -qx "$tool" <<<"$tools" || mcp_fail "no tool $tool"
done
answer="$(call get_my_user_info '{}')"
login="$(jq -r '.content[0].text | fromjson | .Result.login' <<<"$answer" 2> /dev/null || true)"
[[ "$login" == "$account" ]] || mcp_fail "get_my_user_info is not the account $account: $answer"
answer="$(call list_repo_issues "{\"owner\":\"$org\",\"repo\":\"app\"}")"
[[ "$(jq -r '.isError // false' <<<"$answer")" == false ]] || mcp_fail "list_repo_issues failed: $answer"
answer="$(call create_issue "{\"owner\":\"$org\",\"repo\":\"app\",\"title\":\"written through the MCP server\"}")"
[[ "$(jq -r '.isError // false' <<<"$answer")" == true || "$(jq -r '.code // ""' <<<"$answer")" != "" ]] \
  || mcp_fail "create_issue was not refused: $answer"
echo "    reads as $account, writes refused"
# A caller's own Authorization header goes to Forgejo instead of the server's token: the server
# answers 401 to a bad one, never the server's account.
session_header=()
[[ -z "$session" ]] || session_header=(-H "Mcp-Session-Id: $session")
status="$(curl -sS -o "$out/bad-token.txt" -w '%{http_code}' -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' -H "Host: $MCP_HOST" "${session_header[@]}" \
  -H 'Authorization: token 0000000000000000000000000000000000000000' "$mcp_url" \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_my_user_info","arguments":{}}}')"
if [[ "$status" != 401 ]] || grep -q "$account" "$out/bad-token.txt"; then
  mcp_fail "a caller's bad token answers $status, expected 401: $(head -c 300 "$out/bad-token.txt")"
fi
# Another Host name is refused (DNS rebinding protection).
status="$(curl -sS -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' "$mcp_url" \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}')"
[[ "$status" == 403 ]] || mcp_fail "a request for another Host name answers $status, expected 403"
echo "OK: the forge's MCP server reads with its account's token and writes nothing"
