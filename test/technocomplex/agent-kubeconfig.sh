#!/usr/bin/env bash
# Test technocomplex/scripts/agent-kubeconfig.sh (`technocomplex agent-kubeconfig`) against a
# stubbed kubectl (the cluster: agent-reader's ServiceAccount and its token Secrets, and an API
# server that answers the agents' kubeconfig by its token) and a stubbed Infisical CLI and API,
# outside the toolbox. Checks that each run creates a new token, builds and checks the kubeconfig,
# writes it base64 on one line to the Dev agent's project, then revokes the previous token; that a
# failure keeps the previous token and leaves no new one; that a role that does more than read is
# refused; and that no token is printed nor passed on a command line. Needs bash and yq.
set -euo pipefail
repo_root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

store=$work/store cluster=$work/cluster
mkdir -p "$store" "$cluster/secrets" "$work/bin" "$work/home" "$work/instance/values/secret-stores" "$work/instance/values/forge-config"
cat >"$work/instance/values/secret-stores/values.yaml" <<'EOT'
infisical:
  hostAPI: https://infisical.example.com
stores:
  platform:
    infisical: {projectSlug: platform-test, environmentSlug: prod}
EOT
cat >"$work/instance/values/forge-config/tokens.yaml" <<'EOT'
projects:
  agents-dev: {projectSlug: agents-dev-test, environmentSlug: prod}
  agents-ops: {projectSlug: agents-ops-test}
EOT
printf 'apiVersion: v1\nkind: Config\n' >"$work/owner-kubeconfig"

# The cluster: $cluster/serviceaccount when agent-reader is on; one directory per token Secret,
# with its token and its labels. Flags: down (the agents' address unreachable), x509, broad (the
# role does more than read), flaky (the next N reads of a Secret fail), no-delete.
cat >"$work/bin/kubectl" <<EOT
#!/usr/bin/env bash
set -euo pipefail
cluster=$cluster
printf '%s\n' "\$*" >>"$work/kubectl.log"
kubeconfig='' args=() selector=''
while [ "\$#" -gt 0 ]; do
  case \$1 in
    --kubeconfig) kubeconfig=\$2; shift 2 ;;
    -l) selector=\$2; shift 2 ;;
    --context | --namespace | -n | --request-timeout) shift 2 ;;
    *) args+=("\$1"); shift ;;
  esac
done
set -- "\${args[@]}"
if [ -n "\$kubeconfig" ]; then
  # The agents' kubeconfig, against the API server at its address.
  [ ! -e "\$cluster/down" ] || { echo "Unable to connect to the server: dial tcp: i/o timeout" >&2; exit 1; }
  if [ -e "\$cluster/x509" ]; then
    echo "Unable to connect to the server: tls: failed to verify certificate: x509: certificate signed by unknown authority" >&2; exit 1
  fi
  token=\$(sed -n 's/^ *token: //p' "\$kubeconfig")
  if ! grep -qxF -- "\$token" "\$cluster"/secrets/*/token 2>/dev/null; then
    # The API server's cache of authenticated tokens: a revoked token works N more times.
    cached=\$(cat "\$cluster/cache" 2>/dev/null || echo 0)
    if [ "\$cached" -gt 0 ] && grep -qxF -- "\$token" "\$cluster/revoked" 2>/dev/null; then
      echo \$((cached - 1)) >"\$cluster/cache"
    else
      echo "error: You must be logged in to the server (Unauthorized)" >&2; exit 1
    fi
  fi
  [ "\$1 \$2" = "auth can-i" ] || { echo "unexpected: \$*" >&2; exit 1; }
  if [ -e "\$cluster/broad" ]; then echo yes; exit 0; fi
  case "\$3 \$4 \${5:-}" in
    'list pods --all-namespaces') echo yes ;;
    *) echo no; exit 1 ;;
  esac
  exit 0
fi
case "\$1 \${2:-}" in
  'config view') cat "\$cluster/owner-server" 2>/dev/null || echo https://k8s.example.com:6443 ;;
  'get serviceaccount')
    [ -e "\$cluster/serviceaccount" ] || { echo 'Error from server (NotFound): serviceaccounts "agent-reader" not found' >&2; exit 1; }
    echo serviceaccount/agent-reader ;;
  'get secrets')
    [ "\$selector" = app.kubernetes.io/name=agent-reader,app.kubernetes.io/component=agent-token ] || { echo "selector: \$selector" >&2; exit 1; }
    for d in "\$cluster"/secrets/*/; do [ -d "\$d" ] && basename "\$d"; done; true ;;
  'get secret')
    if [ -s "\$cluster/flaky" ]; then
      left=\$(cat "\$cluster/flaky"); echo \$((left - 1)) >"\$cluster/flaky"
      if [ "\$left" -gt 0 ]; then echo "The connection to the server was refused" >&2; exit 1; fi
    fi
    d=\$cluster/secrets/\$3
    [ -d "\$d" ] || { echo "Error from server (NotFound): secrets \"\$3\" not found" >&2; exit 1; }
    printf '{"type": "kubernetes.io/service-account-token", "metadata": {"name": "%s"}, "data": {"ca.crt": "%s", "token": "%s"}}\n' \
      "\$3" "\$(printf 'fake-ca' | base64)" "\$(base64 -w0 <"\$d/token")" ;;
  'delete secret')
    [ ! -e "\$cluster/no-delete" ] || { echo "Error from server (Forbidden)" >&2; exit 1; }
    cat "\$cluster/secrets/\$3/token" >>"\$cluster/revoked" 2>/dev/null || true
    rm -rf "\$cluster/secrets/\$3" ;;
  'create -f')
    name=agent-reader-token-\$RANDOM\$RANDOM
    name=\$(printf '%s' "\$name" | tr '0-9' 'a-j')
    mkdir "\$cluster/secrets/\$name"
    cp "\$3" "\$cluster/secrets/\$name/manifest.yaml"
    printf 'eyJhbGciOiJSUzI1NiJ9.token-%s.sig\n' "\$RANDOM\$RANDOM" >"\$cluster/secrets/\$name/token"
    printf '%s' "\$name" ;;
  *) echo "unexpected: \$*" >&2; exit 1 ;;
esac
EOT
# The Infisical CLI: logged in; `export` prints the store as JSON; `secrets set K=@FILE` writes it
# after checking the target, unless $store.fail exists. Every call's arguments are logged.
cat >"$work/bin/infisical" <<EOT
#!/usr/bin/env bash
set -euo pipefail
store=$store
printf '%s\n' "\$*" >>"$work/infisical.log"
case "\$1 \${2:-}" in
  'login status') exit 0 ;;
  'user get') echo fake.session.token ;;
  'export '*)
    [[ " \$* " == *' --projectId project-id-dev --env prod --path / '* ]] || { echo "wrong project: \$*" >&2; exit 1; }
    yq -n -oj '[]' >"\$store.json"
    for f in "\$store"/*; do
      [ -e "\$f" ] || continue
      NAME=\$(basename "\$f") VALUE=\$(cat "\$f") yq -i -oj '. += [{"key": strenv(NAME), "value": strenv(VALUE)}]' "\$store.json"
    done
    cat "\$store.json" ;;
  'secrets set')
    [ ! -e "\$store.fail" ] || { echo "Infisical is down" >&2; exit 1; }
    shift 2
    [[ " \$* " == *' --projectId project-id-dev --env prod --path / '* ]] && [[ " \$* " == *' --type shared '* ]] \
      || { echo "wrong target: \$*" >&2; exit 1; }
    for arg in "\$@"; do
      case \$arg in *=@*) cp "\${arg#*=@}" "\$store/\${arg%%=*}"; echo "| \${arg%%=*} | ****** |" ;; esac
    done
    # Another run that writes right after this one.
    [ ! -e "\$store.clobber" ] || printf 'apiVersion: v1\nusers:\n  - user: {token: other-run}\n' | base64 -w0 >"\$store/AGENT_KUBECONFIG"
    # Stored, but reported as failed (a timeout after the commit).
    [ ! -e "\$store.fail-after" ] || { echo "timeout" >&2; exit 1; } ;;
  *) echo "unexpected: \$*" >&2; exit 1 ;;
esac
EOT
cat >"$work/bin/curl" <<EOT
#!/usr/bin/env bash
set -euo pipefail
header='' out='' url=''
while [ "\$#" -gt 0 ]; do
  case \$1 in
    -H) header=\${2#@}; shift ;;
    -o) out=\$2; shift ;;
    -*) ;;
    *) url=\$1 ;;
  esac
  shift
done
echo "\$url" >>"$work/curl.log"
[ "\$url" = https://infisical.example.com/api/v1/projects/slug/agents-dev-test ] || { echo "unexpected URL: \$url" >&2; exit 22; }
grep -qx 'Authorization: Bearer fake.session.token' "\$header" || { echo "no session header" >&2; exit 22; }
echo '{"id": "project-id-dev", "slug": "agents-dev-test"}' >"\$out"
EOT
# No waiting in the test.
printf '#!/usr/bin/env bash\nexit 0\n' >"$work/bin/sleep"
chmod +x "$work/bin/"*

run() {
  HOME=$work/home AGENT_KUBECONFIG_TEST=1 KUBECONFIG=$work/owner-kubeconfig TECHNOCOMPLEX_CONTEXT=test PATH="$work/bin:$PATH" \
    "$repo_root/technocomplex/scripts/agent-kubeconfig.sh" "$work/instance" "$repo_root" "$@" </dev/null
}
stored() { base64 -d <"$store/AGENT_KUBECONFIG"; }
tokens() { find "$cluster/secrets" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort | xargs; }
token_of() { cat "$cluster/secrets/$1/token"; }
never_shown() { # TOKEN: in no output nor command line
  local f
  for f in "$work/out" "$work/kubectl.log" "$work/infisical.log" "$work/curl.log"; do
    [ ! -e "$f" ] || ! grep -qF -- "$1" "$f" || fail "the token appears in $(basename "$f")"
  done
}
expect() { grep -qF -- "$1" "$work/out" || fail "expected '$1' in: $(cat "$work/out")"; }

echo "==> agent-reader off: nothing created nor written"
if run >"$work/out" 2>&1; then fail "ran without the ServiceAccount"; fi
expect "turn agent-reader on in the instance first"
if [ -n "$(tokens)" ] || [ -e "$store/AGENT_KUBECONFIG" ]; then fail "something was created or written"; fi

echo "==> first run: a token created, the kubeconfig checked and written base64 on one line"
touch "$cluster/serviceaccount"
echo 2 >"$cluster/flaky"
run >"$work/out" 2>&1 || { cat "$work/out"; fail "first run"; }
expect "Checked: the agents' kubeconfig lists pods"
expect "Written to the Infisical project agents-dev-test (agents-dev, prod): AGENT_KUBECONFIG"
first=$(tokens)
[[ $first =~ ^agent-reader-token-[a-j]+$ ]] || fail "tokens after the first run: '$first'"
yq -e '.type == "kubernetes.io/service-account-token" and .metadata.namespace == "agent-reader"
  and .metadata.annotations["kubernetes.io/service-account.name"] == "agent-reader"
  and .metadata.labels["app.kubernetes.io/component"] == "agent-token"' "$cluster/secrets/$first/manifest.yaml" >/dev/null \
  || fail "the token Secret: $(cat "$cluster/secrets/$first/manifest.yaml")"
[ "$(wc -l <"$store/AGENT_KUBECONFIG")" = 0 ] || fail "AGENT_KUBECONFIG is not on one line"
[ "$(stored | yq '.clusters[0].cluster.server')" = https://k8s.example.com:6443 ] || fail "server: $(stored)"
[ "$(stored | yq '.clusters[0].cluster.certificate-authority-data' | base64 -d)" = fake-ca ] || fail "CA: $(stored)"
[ "$(stored | yq '.users[0].user.token')" = "$(token_of "$first")" ] || fail "token differs"
[ "$(stored | yq '.current-context')" = agent-reader ] || fail "no current context"
grep -q '^--context test --namespace agent-reader get serviceaccount agent-reader' "$work/kubectl.log" \
  || fail "the cluster is not read with the owner's context: $(cat "$work/kubectl.log")"
if grep -- '--kubeconfig' "$work/kubectl.log" | grep -q -- '--context'; then
  fail "the agents' kubeconfig is checked with the owner's context"
fi
never_shown "$(token_of "$first")"

echo "==> second run: renewed, the previous token revoked and refused"
run >"$work/out" 2>&1 || { cat "$work/out"; fail "second run"; }
second=$(tokens)
if [[ ! $second =~ ^agent-reader-token-[a-j]+$ ]] || [ "$second" = "$first" ]; then fail "tokens after the second run: '$second'"; fi
[ "$(stored | yq '.users[0].user.token')" = "$(token_of "$second")" ] || fail "the stored token is not the new one"
expect "Revoked the previous token ($first)."
expect "Checked: the previous token is refused."
never_shown "$(token_of "$second")"

echo "==> --server, the API unreachable from here: written unchecked, then kept"
touch "$cluster/down"
run --server https://api.agents.example.com:6443 >"$work/out" 2>&1 || { cat "$work/out"; fail "--server"; }
expect "warning: the API server does not answer at https://api.agents.example.com:6443"
expect "The previous tokens are kept"
[ "$(stored | yq '.clusters[0].cluster.server')" = https://api.agents.example.com:6443 ] || fail "--server not stored"
[ "$(tokens | wc -w)" = 2 ] || fail "an unchecked run revoked the previous token: $(tokens)"
rm "$cluster/down"
run >"$work/out" 2>&1 || { cat "$work/out"; fail "run after --server"; }
[ "$(stored | yq '.clusters[0].cluster.server')" = https://api.agents.example.com:6443 ] || fail "the stored server is not kept"
[ "$(tokens | wc -w)" = 1 ] || fail "a checked run kept previous tokens: $(tokens)"

echo "==> the API server caches the revoked token a few seconds: asked again"
echo 2 >"$cluster/cache"
run >"$work/out" 2>&1 || { cat "$work/out"; fail "run with a cached token"; }
expect "Checked: the previous token is refused."

echo "==> Infisical reports a failure after storing the value: going on"
touch "$store.fail-after"
run >"$work/out" 2>&1 || { cat "$work/out"; fail "a stored value reported as failed"; }
expect "Infisical reported a failure, but AGENT_KUBECONFIG holds the new kubeconfig"
[ "$(stored | yq '.users[0].user.token')" = "$(token_of "$(tokens)")" ] || fail "the stored token is not the one kept"
rm "$store.fail-after"

echo "==> another run writes meanwhile: nothing revoked"
before_tokens=$(tokens)
touch "$store.clobber"
if run >"$work/out" 2>&1; then fail "revoked while another run wrote"; fi
expect "no previous token was revoked"
rm "$store.clobber"
[[ " $(tokens) " == *" $before_tokens "* ]] || fail "the previous token was revoked: $(tokens)"
run >"$work/out" 2>&1 || { cat "$work/out"; fail "run after the other run"; }
[ "$(tokens | wc -w)" = 1 ] || fail "tokens left: $(tokens)"
current=$(tokens)
before=$(cat "$store/AGENT_KUBECONFIG")

echo "==> failures keep the previous token and leave no new one"
touch "$cluster/broad"
if run >"$work/out" 2>&1; then fail "a broad role was accepted"; fi
expect "can get secrets"
rm "$cluster/broad"
touch "$cluster/x509"
if run --server https://proxy.example.com >"$work/out" 2>&1; then fail "an x509 error was taken for an unreachable server"; fi
expect "does not work with https://proxy.example.com"
rm "$cluster/x509"
touch "$store.fail"
if run >"$work/out" 2>&1; then fail "succeeded without writing to Infisical"; fi
expect "writing AGENT_KUBECONFIG to the Infisical project agents-dev-test failed: nothing was changed"
rm "$store.fail"
[ "$(tokens)" = "$current" ] || fail "tokens after failures: '$(tokens)', expected '$current'"
[ "$(cat "$store/AGENT_KUBECONFIG")" = "$before" ] || fail "written by a failed run"

echo "==> a previous token that cannot be deleted: said, and the run fails"
touch "$cluster/no-delete"
if run >"$work/out" 2>&1; then fail "succeeded without revoking the previous token"; fi
expect "could not be deleted: they stay valid"
rm "$cluster/no-delete"

echo "==> the owner's server on loopback, nothing stored yet: refused"
mv "$store/AGENT_KUBECONFIG" "$work/kept"
echo https://127.0.0.1:6443 >"$cluster/owner-server"
if run >"$work/out" 2>&1; then fail "a loopback server was accepted"; fi
expect "an address of this machine only"
rm "$cluster/owner-server"
mv "$work/kept" "$store/AGENT_KUBECONFIG"

echo "==> wrong arguments and settings"
if run --server= >"$work/out" 2>&1; then fail "--server= accepted"; fi
expect "--server needs a value"
if run --server http://k8s.example.com >"$work/out" 2>&1; then fail "--server http accepted"; fi
expect "--server: not an https URL"
if run --rotate >"$work/out" 2>&1; then fail "--rotate accepted"; fi
expect "usage: technocomplex"
rm "$work/instance/values/forge-config/tokens.yaml"
if run >"$work/out" 2>&1; then fail "ran without tokens.yaml"; fi
expect "the instance repository has no values/forge-config/tokens.yaml"

echo "OK: agent-kubeconfig"
