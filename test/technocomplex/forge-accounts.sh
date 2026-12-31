#!/usr/bin/env bash
# Test technocomplex/scripts/forge-accounts.sh (`technocomplex forge-accounts`) outside the toolbox,
# with a test instance repository, against stubs: the Infisical CLI and API (one directory per
# project, one file per key), and kubectl, whose port-forward starts a fake Forgejo API that issues
# random tokens, and whose exec answers for Forgejo's admin CLI. scripts/forge/forge-tokens.py and
# forge-variable.py of this repository run for real. Checks what is
# written where, that nothing existing is overwritten unless replaced, and that no value is printed.
# Needs bash, yq and python3.
set -euo pipefail
repo_root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
cleanup() {
  pkill -f "$work/bin/fake-forgejo.py" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# A test instance repository: the Infisical projects and the forge's organization.
instance=$work/instance
mkdir -p "$instance/values/forge-config" "$instance/values/secret-stores" "$work/bin" "$work/home" "$work/issued"
platform_slug=platform-test
cat >"$instance/values/secret-stores/values.yaml" <<EOF
infisical:
  hostAPI: https://infisical.example.com
stores:
  platform:
    infisical: {projectSlug: $platform_slug, environmentSlug: prod}
EOF
printf 'organization:\n  name: example\n' >"$instance/values/forge-config/values.yaml"
mkdir -p "$instance/values/forgejo-runner"
printf 'registry:\n  host: forge.example.com\n' >"$instance/values/forgejo-runner/values.yaml"
# The factory's repository, as the clone names it: this repository's origin.
factory_repo=$(git -C "$repo_root" remote get-url origin)
factory_repo=${factory_repo%.git}
factory_repo=${factory_repo##*/}
cat >"$instance/values/forge-config/tokens.yaml" <<'EOF'
projects:
  agents-dev: {projectSlug: agents-dev-test, environmentSlug: prod}
  agents-ops: {projectSlug: agents-ops-test, environmentSlug: prod}
EOF
store=$work/store
mkdir -p "$store/id-platform" "$store/id-dev" "$store/id-ops"
printf forge-admin >"$store/id-platform/FORGEJO_ADMIN_USERNAME"
printf 'Admin-Password-0123456789' >"$store/id-platform/FORGEJO_ADMIN_PASSWORD"
touch "$work/kubeconfig"

# The Infisical CLI: logged in; `export` prints a project as JSON; `secrets set K=@FILE...` writes.
cat >"$work/bin/infisical" <<EOF
#!/usr/bin/env bash
set -euo pipefail
store=$store
project() { local a; while [ "\$#" -gt 0 ]; do [ "\$1" != --projectId ] || { echo "\$2"; return; }; shift; done; }
case "\$1 \${2:-}" in
  'login status') exit 0 ;;
  'user get') echo fake.session.token ;;
  'export '*)
    dir=\$store/\$(project "\$@")
    # RACE_KEY: stored by someone else at the RACE_AT-th read of the project platform.
    if [ -n "\${RACE_KEY:-}" ] && [ "\$(project "\$@")" = id-platform ]; then
      echo x >>"$work/platform-reads"
      [ "\$(wc -l <"$work/platform-reads")" != "\$RACE_AT" ] || printf 'github_pat_someone_else_0123456789abcd' >"\$dir/\$RACE_KEY"
    fi
    [ -d "\$dir" ] || { echo "no project" >&2; exit 1; }
    json=\$(mktemp)
    yq -n -oj '[]' >"\$json"
    for f in "\$dir"/*; do
      [ -e "\$f" ] || continue
      NAME=\$(basename "\$f") VALUE=\$(cat "\$f") yq -i -oj '. += [{"key": strenv(NAME), "value": strenv(VALUE)}]' "\$json"
    done
    cat "\$json"
    rm -f "\$json" ;;
  'secrets set')
    shift 2
    [[ " \$* " == *' --type shared '* ]] || { echo "wrong target: \$*" >&2; exit 1; }
    dir=\$store/\$(project "\$@")
    for arg in "\$@"; do
      case \$arg in
        *=@*) cp "\${arg#*=@}" "\$dir/\${arg%%=*}"; echo "| \${arg%%=*} | ****** |" ;;
      esac
    done ;;
  *) echo "unexpected: \$*" >&2; exit 1 ;;
esac
EOF
# curl: the Infisical API answers the three slugs; nothing else is reached.
cat >"$work/bin/curl" <<EOF
#!/usr/bin/env bash
set -euo pipefail
for arg in "\$@"; do url=\$arg; done
out=''
args=("\$@")
for ((i = 0; i < \${#args[@]}; i++)); do [ "\${args[i]}" != -o ] || out=\${args[i + 1]}; done
case \$url in
  https://infisical.example.com/api/v1/projects/slug/$platform_slug) echo '{"id": "id-platform"}' >"\$out" ;;
  https://infisical.example.com/api/v1/projects/slug/agents-dev-test) echo '{"id": "id-dev"}' >"\$out" ;;
  https://infisical.example.com/api/v1/projects/slug/agents-ops-test) echo '{"id": "id-ops"}' >"\$out" ;;
  *) echo "unexpected URL: \$url" >&2; exit 22 ;;
esac
EOF
# A fake Forgejo API: the accounts and the admin, the admin's basic login, one token each; the
# account `registry` created on request; the factory's repository (once $work/repo exists) and its
# Actions variables (files of $work/variables).
mkdir -p "$work/variables"
cat >"$work/bin/fake-forgejo.py" <<EOF
import base64, http.server, json, os, secrets, sys
ISSUED = "$work/issued"
WORK = "$work"
AUTH = "Basic " + base64.b64encode(b"forge-admin:Admin-Password-0123456789").decode()
USERS = {"dev", "ops", "renovate", "forge-mcp", "release", "forge-admin"}
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def answer(self, code, body=None):
        data = json.dumps(body).encode() if body is not None else b""
        self.send_response(code); self.send_header("Content-Length", str(len(data))); self.end_headers()
        self.wfile.write(data)
    def body(self):
        return json.loads(self.rfile.read(int(self.headers["Content-Length"])))
    def users(self):
        users = USERS | ({"registry"} if os.path.exists(os.path.join(WORK, "registry-account")) else set())
        # The marker file stands for an instance whose forge-config has not created forge-mcp yet.
        return users - {"forge-mcp"} if os.path.exists(os.path.join(WORK, "no-forge-mcp")) else users
    def route(self):
        if self.headers.get("Authorization") != AUTH:
            return self.answer(401, {"message": "unauthorized"})
        parts = self.path.split("?")[0].strip("/").split("/")
        if parts[:4] == ["api", "v1", "admin", "users"]:
            if self.command == "POST" and len(parts) == 4:
                body = self.body()
                if body["username"] != "registry" or not body.get("restricted"):
                    return self.answer(422, {"message": "unexpected account"})
                open(os.path.join(WORK, "registry-account"), "w").close()
                return self.answer(201, {"login": "registry"})
            if self.command == "PATCH" and len(parts) == 5 and parts[4] in self.users():
                if self.body().get("max_repo_creation") != 0:
                    return self.answer(422, {"message": "no repository limit"})
                return self.answer(200, {"login": parts[4]})
            return self.answer(405)
        if parts[:3] == ["api", "v1", "repos"] and len(parts) >= 5:
            if parts[3] != "example" or not os.path.exists(os.path.join(WORK, "repo")):
                return self.answer(404, {"message": "not found"})
            if len(parts) == 5 and self.command == "GET":
                return self.answer(200, {"full_name": parts[3] + "/" + parts[4]})
            if parts[5:7] == ["actions", "variables"] and len(parts) == 8:
                path = os.path.join(WORK, "variables", parts[7])
                if self.command == "GET":
                    if not os.path.exists(path):
                        return self.answer(404, {"message": "not found"})
                    return self.answer(200, {"name": parts[7], "data": open(path).read()})
                if self.command in ("POST", "PUT"):
                    if (self.command == "POST") == os.path.exists(path):
                        return self.answer(409, {"message": "wrong method"})
                    with open(path, "w") as f:
                        f.write(self.body()["value"])
                    return self.answer(201 if self.command == "POST" else 204)
            return self.answer(405)
        # api v1 users NAME [tokens [NAME]]
        if len(parts) < 4 or parts[:3] != ["api", "v1", "users"] or parts[3] not in self.users():
            return self.answer(404, {"message": "not found"})
        user = parts[3]
        if len(parts) == 4 and self.command == "GET":
            return self.answer(200, {"login": user, "is_admin": user == "forge-admin"})
        if len(parts) == 6 and self.command == "DELETE":
            path = os.path.join(ISSUED, user)
            if os.path.exists(path):
                os.rename(path, path + ".revoked")
                return self.answer(204)
            return self.answer(404, {"message": "not found"})
        if len(parts) == 5 and self.command == "POST":
            body = self.body()
            if os.path.exists(os.path.join(ISSUED, user)):
                return self.answer(400, {"message": "access token name has been used already"})
            token = secrets.token_hex(20)
            with open(os.path.join(ISSUED, user), "w") as f:
                f.write(token)
            with open(os.path.join(ISSUED, user + ".scopes"), "w") as f:
                f.write(" ".join(body["scopes"]))
            return self.answer(201, {"name": body["name"], "sha1": token})
        return self.answer(405)
    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = route
server = http.server.HTTPServer(("127.0.0.1", 0), H)
print(f"Forwarding from 127.0.0.1:{server.server_port} -> 3000", flush=True)
server.serve_forever()
EOF
cat >"$work/bin/kubectl" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$work/kubectl.log"
[[ " \$* " == *' --kubeconfig $work/kubeconfig '* ]] || { echo "no kubeconfig" >&2; exit 1; }
case " \$* " in
  *' --namespace forgejo port-forward '*' service/forgejo-http :3000 '*) exec python3 "$work/bin/fake-forgejo.py" ;;
  *' --namespace forgejo get pod '*'--selector app.kubernetes.io/name=forgejo,app.kubernetes.io/instance=forgejo '*) echo pod/forgejo-abc ;;
  *' --namespace forgejo exec pod/forgejo-abc --container forgejo -- forgejo admin user create-authorized-integration '*)
    [ ! -e "$work/fail-exec" ] || { echo "user does not exist" >&2; exit 1; }
    echo x >>"$work/integrations"
    printf '{"message": "Authorized integration was successfully created.", "audience": "u:5:%s"}\n' "\$(wc -l <"$work/integrations" | tr -d ' ')" ;;
  *) echo "unexpected: \$*" >&2; exit 1 ;;
esac
EOF
chmod +x "$work/bin/infisical" "$work/bin/curl" "$work/bin/kubectl"

script=$repo_root/technocomplex/scripts/forge-accounts.sh
run() { # the script as technocomplex runs it, without a terminal; standard input from the caller
  HOME=$work/home FORGE_ACCOUNTS_TEST=1 KUBECONFIG=$work/kubeconfig TECHNOCOMPLEX_CONTEXT='' PATH="$work/bin:$PATH" \
    "$script" "$instance" "$repo_root" "$@"
}
value() { cat "$store/$1/$2"; }
no_value_printed() { # OUTPUT FILE
  local f
  for f in "$store"/*/* "$work"/issued/*; do
    case $f in *.scopes) continue ;; esac
    [ -f "$f" ] || continue
    if [ "$(wc -c <"$f")" -ge 8 ] && grep -qF -- "$(cat "$f")" "$1"; then fail "the value of $f was printed"; fi
  done
}
mirror=github_pat_11ABCDEFG0123456789_abcdefghijklmnopqrstuvwxyz0123456789
renovate_github=github_pat_11ZYXWVUT0123456789_zyxwvutsrqponmlkjihgfedcba9876543210
read_github=github_pat_11READREAD0123456789_readonlyreadonlyreadonlyreadonly012345

# 1. First run: the five forge tokens, each in its project, and the three GitHub tokens.
printf '%s\n' "$mirror" "$read_github" "$renovate_github" | run >"$work/out1" 2>&1 || { cat "$work/out1"; fail "first run failed"; }
[ "$(value id-dev FORGE_DEV_TOKEN)" = "$(cat "$work/issued/dev")" ] || fail "Dev's token is not the one issued"
[ "$(value id-ops FORGE_OPS_TOKEN)" = "$(cat "$work/issued/ops")" ] || fail "Ops's token is not the one issued"
[ "$(value id-platform RENOVATE_FORGE_TOKEN)" = "$(cat "$work/issued/renovate")" ] || fail "Renovate's token"
[ "$(value id-platform FORGE_MCP_TOKEN)" = "$(cat "$work/issued/forge-mcp")" ] || fail "the forge MCP server's token"
[ "$(value id-platform FORGE_MIRROR_GITHUB_TOKEN)" = "$mirror" ] || fail "mirror token"
[ "$(value id-platform RENOVATE_GITHUB_COM_TOKEN)" = "$renovate_github" ] || fail "Renovate's GitHub token"
[ "$(value id-platform FORGE_GITHUB_READ_TOKEN)" = "$read_github" ] || fail "read-only GitHub token"
for f in id-dev/FORGE_OPS_TOKEN id-ops/FORGE_DEV_TOKEN id-platform/FORGE_DEV_TOKEN; do
  [ ! -e "$store/$f" ] || fail "a token went to another agent's project: $f"
done
[ "$(cat "$work/issued/dev.scopes")" = "write:repository write:issue read:user" ] || fail "Dev's scopes"
[ "$(cat "$work/issued/ops.scopes")" = "read:repository write:issue read:user" ] || fail "Ops's scopes"
[ "$(cat "$work/issued/forge-mcp.scopes")" = "read:repository read:issue read:user" ] || fail "the forge MCP server's scopes"
[ "$(value id-platform FORGEJO_RUNNER_SCALER_TOKEN)" = "$(cat "$work/issued/forge-admin")" ] || fail "the scaler's token"
[ "$(cat "$work/issued/forge-admin.scopes")" = "read:organization" ] || fail "the scaler's scopes"
[ -e "$work/registry-account" ] || fail "the registry's account was not created"
[ "$(value id-platform FORGE_REGISTRY_PULL_TOKEN)" = "$(cat "$work/issued/registry")" ] || fail "the registry's pull token"
[ "$(cat "$work/issued/registry.scopes")" = "read:package" ] || fail "the registry's scopes"
[ "$(value id-platform FORGE_REGISTRY_HOST)" = forge.example.com ] || fail "the registry's host"
grep -q "example/$factory_repo is not on the forge yet" "$work/out1" || fail "no repository: $(cat "$work/out1")"
[ ! -e "$work/integrations" ] || fail "an Authorized Integration was created without the repository"
no_value_printed "$work/out1"

# 1b. The factory's repository on the forge: the publication's Authorized Integration, of release,
# for the images workflow on main or a version tag, write:package; its audience in the variable.
touch "$work/repo"
rm -f "$work/kubectl.log"
run </dev/null >"$work/out1b" 2>&1 || { cat "$work/out1b"; fail "the run with the repository failed"; }
[ "$(wc -l <"$work/integrations")" = 1 ] || fail "no Authorized Integration created"
[ "$(cat "$work/variables/FORGE_PUBLISH_AUDIENCE")" = u:5:1 ] || fail "the audience is not in the variable"
prefix="example/$factory_repo/.forgejo/workflows/images.yaml"
for arg in "--username release" "--issuer urn:forgejo:authorized-integrations:actions" \
  "--claim-eq repository=example/$factory_repo" "--claim-glob-in workflow_ref=$prefix@refs/heads/main,$prefix@refs/tags/v*" \
  "--claim-glob-in ref=refs/heads/main,refs/tags/v*" "--claim-in event_name=push,workflow_dispatch" \
  "--scope write:package"; do
  sed 's/$/ /' "$work/kubectl.log" | grep -qF -- " $arg " || fail "the Authorized Integration lacks $arg: $(grep exec "$work/kubectl.log")"
done
[ -f "$repo_root/.forgejo/workflows/images.yaml" ] || fail "the integration names a workflow that does not exist"
# Forgejo refuses a repository-specific integration with a package scope (#139): no --repo.
! grep exec "$work/kubectl.log" | grep -q -- ' --repo ' || fail "the Authorized Integration is restricted to repositories (Forgejo refuses it with write:package)"
grep -q 'Created the publication' "$work/out1b" || fail "not reported: $(cat "$work/out1b")"
if grep -q 'Admin-Password' "$work/out1" "$work/kubectl.log"; then fail "the admin password was printed or passed"; fi

# 2. Second run: nothing issued, nothing asked, nothing created (Forgejo's API only read).
cp -r "$store" "$work/before"
rm -f "$work/kubectl.log"
run </dev/null >"$work/out2" 2>&1 || { cat "$work/out2"; fail "second run failed"; }
diff -r "$work/before" "$store" >/dev/null || fail "the second run changed the store"
grep -q 'Nothing to write' "$work/out2" || fail "second run: $(cat "$work/out2")"
! grep -q ' exec ' "$work/kubectl.log" || fail "the second run created an Authorized Integration"
[ "$(wc -l <"$work/integrations")" = 1 ] || fail "the second run created an Authorized Integration"

# 2b. --replace publish: a new integration, its audience in the variable; no token issued.
cp -r "$store" "$work/before2b"
run --replace publish </dev/null >"$work/out2b" 2>&1 || { cat "$work/out2b"; fail "--replace publish failed"; }
[ "$(wc -l <"$work/integrations")" = 2 ] || fail "--replace publish created no integration"
[ "$(cat "$work/variables/FORGE_PUBLISH_AUDIENCE")" = u:5:2 ] || fail "--replace publish did not update the variable"
diff -r "$work/before2b" "$store" >/dev/null || fail "--replace publish changed the store"

# 2c. The integration failing after a token was issued: the token is written all the same (issuing
# revoked the previous one), and the run ends in an error.
touch "$work/fail-exec"
old=$(value id-dev FORGE_DEV_TOKEN)
if run --replace dev --replace publish </dev/null >"$work/out2c" 2>&1; then fail "a failed integration did not fail the run"; fi
if [ "$(value id-dev FORGE_DEV_TOKEN)" = "$old" ] || [ "$(value id-dev FORGE_DEV_TOKEN)" != "$(cat "$work/issued/dev")" ]; then
  fail "the issued token was not written after the integration failed: $(cat "$work/out2c")"
fi
grep -q "creating the publication's Authorized Integration failed" "$work/out2c" || fail "no reason given: $(cat "$work/out2c")"
[ "$(cat "$work/variables/FORGE_PUBLISH_AUDIENCE")" = u:5:2 ] || fail "the variable changed although the integration failed"
rm "$work/fail-exec"

# 3. --replace dev: only Dev's token changes, and the old one is revoked.
old=$(value id-dev FORGE_DEV_TOKEN)
run --replace dev </dev/null >"$work/out3" 2>&1 || { cat "$work/out3"; fail "replace failed"; }
[ "$(value id-dev FORGE_DEV_TOKEN)" != "$old" ] || fail "not replaced"
[ "$(cat "$work/issued/dev.revoked")" = "$old" ] || fail "the old token was not revoked"
[ "$(value id-ops FORGE_OPS_TOKEN)" = "$(cat "$work/before/id-ops/FORGE_OPS_TOKEN")" ] || fail "replace changed Ops's token"
grep -q 'Written to the Infisical project agents-dev-test (agents-dev): FORGE_DEV_TOKEN$' "$work/out3" \
  || fail "replace wrote more: $(cat "$work/out3")"
no_value_printed "$work/out3"

# 3b. The account forge-mcp does not exist yet (an instance upgraded before forge-config ran): the
# other tokens are still issued, with a warning; asking for it fails; once it exists, it is issued.
touch "$work/no-forge-mcp"
rm "$store/id-platform/FORGE_MCP_TOKEN"
old=$(value id-dev FORGE_DEV_TOKEN)
run --replace dev </dev/null >"$work/out3b" 2>&1 || { cat "$work/out3b"; fail "a missing forge-mcp account stopped the run"; }
[ "$(value id-dev FORGE_DEV_TOKEN)" != "$old" ] || fail "Dev's token was not replaced without the forge-mcp account"
[ ! -e "$store/id-platform/FORGE_MCP_TOKEN" ] || fail "a forge-mcp token was written without its account"
grep -q 'the forge account of forge-mcp does not exist yet' "$work/out3b" || fail "no warning: $(cat "$work/out3b")"
if run --replace forge-mcp </dev/null >"$work/out3c" 2>&1; then fail "--replace forge-mcp succeeded without its account"; fi
rm "$work/no-forge-mcp"
run </dev/null >"$work/out3d" 2>&1 || { cat "$work/out3d"; fail "the run after forge-mcp's account was created failed"; }
[ "$(value id-platform FORGE_MCP_TOKEN)" = "$(cat "$work/issued/forge-mcp")" ] || fail "forge-mcp's token once its account exists"

# 4. A missing token with no admin login in the store: refused, nothing written.
rm "$store/id-ops/FORGE_OPS_TOKEN" "$store/id-platform/FORGEJO_ADMIN_PASSWORD"
cp -r "$store" "$work/before4"
if run </dev/null >"$work/out4" 2>&1; then fail "ran without the admin login"; fi
grep -q 'run technocomplex forge-secrets first' "$work/out4" || fail "no admin login: $(cat "$work/out4")"
diff -r "$work/before4" "$store" >/dev/null || fail "the refused run changed the store"
printf 'Admin-Password-0123456789' >"$store/id-platform/FORGEJO_ADMIN_PASSWORD"

# 5. No kubeconfig while a forge token is missing: the forge tokens are skipped, the GitHub ones
# are still asked and written.
rm "$store/id-platform/RENOVATE_GITHUB_COM_TOKEN"
missing_ops=$(ls "$store/id-ops")
printf '%s\n' "$renovate_github" | HOME=$work/home FORGE_ACCOUNTS_TEST=1 KUBECONFIG='' \
  PATH="$work/bin:$PATH" "$script" "$instance" "$repo_root" >"$work/out5" 2>&1 || { cat "$work/out5"; fail "the run without a kubeconfig failed"; }
grep -q 'No kubeconfig: the forge tokens of ops are not issued' "$work/out5" || fail "no kubeconfig: $(cat "$work/out5")"
[ "$(value id-platform RENOVATE_GITHUB_COM_TOKEN)" = "$renovate_github" ] || fail "the GitHub token was not written without a kubeconfig"
[ "$(ls "$store/id-ops")" = "$missing_ops" ] || fail "a forge token was written without a kubeconfig"

# 5b. A wrong GitHub token stops the run before any forge token is issued (none is revoked).
rm "$store/id-platform/RENOVATE_GITHUB_COM_TOKEN"
cp "$work/issued/renovate" "$work/renovate-before"
if printf '%s\n' 'github_pat_with space' | run --replace renovate >"$work/out5b" 2>&1; then fail "a wrong token was accepted"; fi
cmp -s "$work/renovate-before" "$work/issued/renovate" || fail "a forge token was issued before the GitHub token was checked"
printf '%s\n' "$renovate_github" >"$store/id-platform/RENOVATE_GITHUB_COM_TOKEN.tmp"
tr -d '\n' <"$store/id-platform/RENOVATE_GITHUB_COM_TOKEN.tmp" >"$store/id-platform/RENOVATE_GITHUB_COM_TOKEN"
rm "$store/id-platform/RENOVATE_GITHUB_COM_TOKEN.tmp"

# 6. GitHub tokens: a wrong one writes nothing; an empty answer skips it.
rm "$store/id-platform/FORGE_MIRROR_GITHUB_TOKEN"
cp -r "$store" "$work/before6"
if printf '%s\n' not-a-token | run >"$work/out6" 2>&1; then fail "a wrong GitHub token was accepted"; fi
diff -r "$work/before6" "$store" >/dev/null || fail "the refused run changed the store"
run </dev/null >"$work/out7" 2>&1 || { cat "$work/out7"; fail "the run with skips failed"; }
grep -q 'Skipped: FORGE_MIRROR_GITHUB_TOKEN' "$work/out7" || fail "no skip message: $(cat "$work/out7")"
[ -s "$store/id-ops/FORGE_OPS_TOKEN" ] || fail "Ops's token was not issued with the skip"
no_value_printed "$work/out7"

# 6b. A GitHub token stored by someone else during the run, after the forge tokens were issued:
# that one is not written, the forge tokens are (issuing revoked the previous ones).
rm -f "$store/id-platform/FORGE_MIRROR_GITHUB_TOKEN" "$work/platform-reads"
old=$(value id-dev FORGE_DEV_TOKEN)
printf '%s\n' "$mirror" | RACE_KEY=FORGE_MIRROR_GITHUB_TOKEN RACE_AT=3 run --replace dev >"$work/out6b" 2>&1 \
  || { cat "$work/out6b"; fail "the run with a concurrent GitHub token failed"; }
grep -q 'FORGE_MIRROR_GITHUB_TOKEN was stored in Infisical during this run' "$work/out6b" || fail "no warning: $(cat "$work/out6b")"
[ "$(value id-platform FORGE_MIRROR_GITHUB_TOKEN)" = github_pat_someone_else_0123456789abcd ] || fail "the concurrent token was overwritten"
if [ "$(value id-dev FORGE_DEV_TOKEN)" = "$old" ] || [ "$(value id-dev FORGE_DEV_TOKEN)" != "$(cat "$work/issued/dev")" ]; then
  fail "the issued forge token was not written"
fi

# 6c. --github-only: only the missing GitHub token is asked; no forge token, no cluster.
rm -f "$store/id-platform/FORGE_GITHUB_READ_TOKEN" "$store/id-ops/FORGE_OPS_TOKEN" "$work/kubectl.log"
printf '%s\n' "$read_github" | run --github-only >"$work/out6c" 2>&1 || { cat "$work/out6c"; fail "--github-only failed"; }
[ "$(value id-platform FORGE_GITHUB_READ_TOKEN)" = "$read_github" ] || fail "--github-only did not write the read token"
[ ! -e "$store/id-ops/FORGE_OPS_TOKEN" ] || fail "--github-only issued a forge token"
[ ! -e "$work/kubectl.log" ] || fail "--github-only reached the cluster"
run --github-only </dev/null >"$work/out6d" 2>&1 || { cat "$work/out6d"; fail "--github-only again failed"; }
grep -q 'Nothing to write: the GitHub tokens are already in Infisical' "$work/out6d" || fail "--github-only again: $(cat "$work/out6d")"
no_value_printed "$work/out6c"
run </dev/null >/dev/null 2>&1 || fail "the run that issues Ops's token again failed"

# 6e. --runner-only: only the runner's tokens and the registry's host, nothing asked, nothing
# created, even with a forge token missing.
rm -f "$store/id-platform/FORGEJO_RUNNER_SCALER_TOKEN" "$store/id-ops/FORGE_OPS_TOKEN" "$store/id-platform/FORGE_GITHUB_READ_TOKEN" \
  "$store/id-platform/FORGE_REGISTRY_PULL_TOKEN" "$store/id-platform/FORGE_REGISTRY_HOST" "$work/variables/FORGE_PUBLISH_AUDIENCE"
run --runner-only </dev/null >"$work/out6e" 2>&1 || { cat "$work/out6e"; fail "--runner-only failed"; }
[ "$(value id-platform FORGEJO_RUNNER_SCALER_TOKEN)" = "$(cat "$work/issued/forge-admin")" ] || fail "--runner-only: the scaler's token"
[ "$(value id-platform FORGE_REGISTRY_PULL_TOKEN)" = "$(cat "$work/issued/registry")" ] || fail "--runner-only: the registry's token"
[ "$(value id-platform FORGE_REGISTRY_HOST)" = forge.example.com ] || fail "--runner-only: the registry's host"
[ ! -e "$work/variables/FORGE_PUBLISH_AUDIENCE" ] || fail "--runner-only created the Authorized Integration"
[ ! -e "$store/id-ops/FORGE_OPS_TOKEN" ] || fail "--runner-only issued another forge token"
[ ! -e "$store/id-platform/FORGE_GITHUB_READ_TOKEN" ] || fail "--runner-only wrote a GitHub token"
no_value_printed "$work/out6e"
run --runner-only </dev/null >"$work/out6f" 2>&1 || { cat "$work/out6f"; fail "--runner-only again failed"; }
grep -q "Nothing to write: the runner's tokens and the registry's host are already in Infisical" "$work/out6f" || fail "--runner-only again: $(cat "$work/out6f")"
printf '%s\n' "$read_github" | run >/dev/null 2>&1 || fail "the run that issues Ops's token again failed"

# 7. Options are checked.
if run --replace FORGE_DEV_TOKEN </dev/null >/dev/null 2>&1; then fail "unknown --replace accepted"; fi
if run --github-only --runner-only </dev/null >/dev/null 2>&1; then fail "--github-only with --runner-only accepted"; fi
if HOME=$work/home FORGE_ACCOUNTS_TEST=1 KUBECONFIG=$work/kubeconfig TECHNOCOMPLEX_CONTEXT='a b' PATH="$work/bin:$PATH" \
  "$script" "$instance" "$repo_root" </dev/null >/dev/null 2>&1; then fail "a context with a space accepted"; fi

# 8. A tokens.yaml whose slugs are still placeholders: refused, nothing written.
printf 'projects:\n  agents-dev: {projectSlug: __AGENTS_DEV_SLUG__}\n  agents-ops: {projectSlug: __AGENTS_OPS_SLUG__}\n' \
  >"$instance/values/forge-config/tokens.yaml"
cp -r "$store" "$work/before8"
if run </dev/null >"$work/out8" 2>&1; then fail "ran with the placeholder slugs"; fi
grep -q 'no Infisical project slug for agents-dev yet' "$work/out8" || fail "placeholders: $(cat "$work/out8")"
diff -r "$work/before8" "$store" >/dev/null || fail "the refused run changed the store"
# --github-only reads the platform project only: the agents' slugs do not matter to it.
run --github-only </dev/null >"$work/out8b" 2>&1 || { cat "$work/out8b"; fail "--github-only needed the agents' projects"; }
run --runner-only </dev/null >"$work/out8c" 2>&1 || { cat "$work/out8c"; fail "--runner-only needed the agents' projects"; }

# 9. An instance without the token projects is refused.
rm "$instance/values/forge-config/tokens.yaml"
if run </dev/null >"$work/out9" 2>&1; then fail "ran without tokens.yaml"; fi
grep -q 'has no values/forge-config/tokens.yaml' "$work/out9" || fail "no tokens.yaml: $(cat "$work/out9")"
# --runner-only needs neither tokens.yaml nor the agents' projects, but needs the cluster.
rm -f "$store/id-platform/FORGEJO_RUNNER_SCALER_TOKEN"
run --runner-only </dev/null >"$work/out9b" 2>&1 || { cat "$work/out9b"; fail "--runner-only needed tokens.yaml"; }
[ -s "$store/id-platform/FORGEJO_RUNNER_SCALER_TOKEN" ] || fail "--runner-only without tokens.yaml issued nothing"
rm -f "$store/id-platform/FORGEJO_RUNNER_SCALER_TOKEN"
if HOME=$work/home FORGE_ACCOUNTS_TEST=1 KUBECONFIG='' PATH="$work/bin:$PATH" \
  "$script" "$instance" "$repo_root" --runner-only </dev/null >"$work/out9c" 2>&1; then
  fail "--runner-only succeeded without a kubeconfig"
fi
grep -q "no kubeconfig: the runner's tokens cannot be issued" "$work/out9c" || fail "no kubeconfig: $(cat "$work/out9c")"
echo "forge-accounts: all tests passed"
