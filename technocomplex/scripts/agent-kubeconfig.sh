#!/usr/bin/env bash
# technocomplex agent-kubeconfig: the read-only kubeconfig of the factory's agents that run outside
# the cluster (docs/agent-reader.md), created or renewed, and written to Infisical with the owner's
# own Infisical login. Runs in the toolbox image, called by `technocomplex agent-kubeconfig`, with
# /tmp on a tmpfs (HOME, the Infisical session, the tokens and the kubeconfig live there and go away
# with the container), the instance repository and the ai-factory clone mounted read-only, and the
# owner's kubeconfig (KUBECONFIG; its context in TECHNOCOMPLEX_CONTEXT, empty for the current one).
#
# Usage: agent-kubeconfig.sh INSTANCE_DIR FACTORY_CLONE [--server URL]
#
#   INSTANCE_DIR    the instance repository
#   FACTORY_CLONE   the ai-factory clone of the command (the namespace of agent-reader, from its
#                   apps/values.yaml)
#   --server URL    the API server's address, as the agents reach it (default: the one of the
#                   kubeconfig already stored, else the owner's)
#
# Every run renews it, in this order, so that the agents never lose a working kubeconfig:
#   1. a new long-lived token of the ServiceAccount agent-reader: a Secret of type
#      kubernetes.io/service-account-token, created here, outside Git (Argo CD does not track it);
#   2. the kubeconfig (API server URL, the cluster's CA, that token), checked with the cluster: it
#      lists pods, and can neither read Secrets, exec, create nor delete;
#   3. written to AGENT_KUBECONFIG, base64-encoded on one line, in the Infisical project of the Dev
#      agent (agents-dev of the instance's values/forge-config/tokens.yaml, where FORGE_DEV_TOKEN
#      is), at /;
#   4. the previous tokens revoked (their Secrets deleted), and the cluster checked to refuse them.
# A failure before step 4 deletes the new token and keeps the previous one. No value is ever
# printed.
set -euo pipefail
shopt -s inherit_errexit
umask 077

fail() {
  echo "error: $*" >&2
  exit 1
}

usage="usage: technocomplex [--kubeconfig PATH] [--context NAME] agent-kubeconfig [--server URL]"
[ "$#" -ge 2 ] || fail "usage: agent-kubeconfig.sh INSTANCE_DIR FACTORY_CLONE [ARGS...]"
instance=$1 factory_clone=$2
shift 2
server=''
while [ "$#" -gt 0 ]; do
  case $1 in
    --server)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then fail "$1 needs a value
$usage"; fi
      server=$2; shift 2 ;;
    --server=*)
      server=${1#*=}
      [ -n "$server" ] || fail "--server needs a value
$usage"
      shift ;;
    *) fail "$usage" ;;
  esac
done
url_pattern='^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$'
[ -z "$server" ] || [[ $server =~ $url_pattern ]] || fail "--server: not an https URL: $server"
key=AGENT_KUBECONFIG
rerun="technocomplex agent-kubeconfig${server:+ --server $server}"

stores=$instance/values/secret-stores/values.yaml
token_stores=$instance/values/forge-config/tokens.yaml
for file in "$stores" "$token_stores"; do
  [ -f "$file" ] || fail "the instance repository has no ${file#"$instance"/}: where is the Dev agent's Infisical project?"
done
domain=$(yq '.infisical.hostAPI // ""' "$stores")
[[ $domain =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || fail "infisical.hostAPI of $stores is not an https URL"
slug=$(yq '.projects["agents-dev"].projectSlug // ""' "$token_stores")
environment=$(yq '.projects["agents-dev"].environmentSlug // "prod"' "$token_stores")
[[ $slug =~ ^[a-z0-9-]+$ ]] || fail "no Infisical project slug for agents-dev in $token_stores"
[[ $environment =~ ^[a-z0-9-]+$ ]] || fail "the environment slug of agents-dev in $token_stores is not a slug"
namespace=$(yq '.applications["agent-reader"].namespace // ""' "$factory_clone/apps/values.yaml")
[[ $namespace =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || fail "no namespace for agent-reader in $factory_clone/apps/values.yaml"
account=agent-reader
# The tokens this command creates, and only them.
selector=app.kubernetes.io/name=agent-reader,app.kubernetes.io/component=agent-token

context=${TECHNOCOMPLEX_CONTEXT:-}
[ -z "$context" ] || [[ $context =~ ^[A-Za-z0-9@._:/-]+$ ]] || fail "--context: not a context name"
if [ -z "${KUBECONFIG:-}" ] || [ ! -r "$KUBECONFIG" ]; then
  fail "no kubeconfig: agent-kubeconfig needs the cluster (--kubeconfig)"
fi
k() { kubectl ${context:+--context "$context"} "$@"; }

# --- Where plaintext may live -------------------------------------------------------------------

# AGENT_KUBECONFIG_TEST is set by test/technocomplex/agent-kubeconfig.sh only, whose stubs hold no
# real value.
on_tmpfs() {
  [ -n "${AGENT_KUBECONFIG_TEST:-}" ] && return 0
  case $(realpath -m "$1") in
    /tmp | /tmp/*) [ "$(stat -f -c %T /tmp)" = tmpfs ] ;;
    *) return 1 ;;
  esac
}
on_tmpfs "$HOME" || fail "HOME must be on a tmpfs /tmp: run it through technocomplex agent-kubeconfig"
work=$(mktemp -d /tmp/agent-kubeconfig.XXXXXX)
on_tmpfs "$work" || fail "$work must be on the tmpfs /tmp"
# The new token, deleted again when the run stops before it is stored.
new=''
cleanup() {
  if [ -n "$new" ]; then
    k --namespace "$namespace" delete secret "$new" --wait=false >/dev/null 2>&1 \
      || echo "warning: delete the unused token Secret $namespace/$new by hand" >&2
  fi
  rm -rf "$work"
}
trap cleanup EXIT
export INFISICAL_DISABLE_TELEMETRY=1

# --- The ServiceAccount, and the tokens already there ------------------------------------------

if ! k --namespace "$namespace" get serviceaccount "$account" -o name >/dev/null 2>"$work/kubectl.err"; then
  grep -q NotFound "$work/kubectl.err" \
    && fail "no ServiceAccount $namespace/$account: turn agent-reader on in the instance first (applications.agent-reader.enabled=true, docs/agent-reader.md#turn-it-on)"
  fail "cannot reach the cluster with your kubeconfig: $(head -c 300 "$work/kubectl.err")"
fi
k --namespace "$namespace" get secrets -l "$selector" -o 'jsonpath={range .items[*]}{.metadata.name}{"\n"}{end}' \
  >"$work/old" 2>"$work/kubectl.err" || fail "cannot list the agents' tokens: $(head -c 300 "$work/kubectl.err")"
mapfile -t old <"$work/old"

# --- The owner's Infisical login, the project, and the kubeconfig stored -----------------------

if ! infisical login status --domain "$domain" >/dev/null 2>&1; then
  if [ ! -t 0 ] || [ ! -t 1 ]; then fail "the Infisical login is asked in the terminal: run in a terminal"; fi
  echo "Log in to Infisical ($domain) with your own account: the session stays in this container."
  echo "With the browser login, open the address it prints on this machine (it answers on 127.0.0.1)."
  infisical login --domain "$domain" || fail "the Infisical login failed: nothing was changed"
fi
# The session token goes to curl in a header file, never on a command line.
token=$(infisical user get token --plain --domain "$domain") || fail "cannot read the Infisical session"
printf 'Authorization: Bearer %s\n' "$token" >"$work/auth-header"
unset token
curl -sSf --retry 3 -H "@$work/auth-header" -o "$work/project.json" "$domain/api/v1/projects/slug/$slug" \
  || fail "cannot find the Infisical project $slug (agents-dev): does it exist, and is your account a member?"
rm -f "$work/auth-header"
project_id=$(yq -p json -oy '.id // ""' "$work/project.json")
[[ $project_id =~ ^[A-Za-z0-9-]+$ ]] || fail "no project ID for the slug $slug"
target=(--domain "$domain" --projectId "$project_id" --env "$environment" --path /)
# The value of AGENT_KUBECONFIG in the project, into $work/stored (empty when missing).
read_stored() {
  infisical export "${target[@]}" --silent --expand=false --include-imports=false --format json \
    >"$work/export.json" || return 1
  [ "$(yq -p json -oy 'type' "$work/export.json" 2>/dev/null)" = '!!seq' ] || return 1
  NAME=$key yq -p json -oy -r '[.[] | select(.key == strenv(NAME))] | .[0].value // ""' "$work/export.json" \
    | tr -d '\n' >"$work/stored"
  rm -f "$work/export.json"
}
read_stored || fail "cannot read the Infisical project $slug (environment $environment): nothing was changed"

# The API server: --server, else the one of the kubeconfig stored, else the owner's.
if [ -z "$server" ] && [ -s "$work/stored" ]; then
  server=$(base64 -d <"$work/stored" 2>/dev/null | yq '.clusters[0].cluster.server // ""' 2>/dev/null || true)
  [[ $server =~ $url_pattern ]] || server=''
fi
rm -f "$work/stored"
if [ -z "$server" ]; then
  server=$(k config view --minify -o 'jsonpath={.clusters[0].cluster.server}' 2>/dev/null || true)
  [[ $server =~ $url_pattern ]] || fail "the server of your kubeconfig is not an https URL ('$server'): give the agents' one with --server"
  # An address of this machine only (a tunnel, a port-forward, a local cluster) is not the
  # agents'. Best effort: --server is taken as given.
  case ${server#https://} in
    localhost | localhost[:/]* | 127.* | '[::1]'* | 0.0.0.0* | host.docker.internal* | kubernetes.docker.internal*)
      fail "the server of your kubeconfig is $server, an address of this machine only: give the one the agents reach with --server" ;;
  esac
fi

# --- A new token ------------------------------------------------------------------------------

cat >"$work/new-secret.yaml" <<EOF
apiVersion: v1
kind: Secret
type: kubernetes.io/service-account-token
metadata:
  generateName: $account-token-
  namespace: $namespace
  labels:
    app.kubernetes.io/name: agent-reader
    app.kubernetes.io/component: agent-token
    app.kubernetes.io/managed-by: technocomplex
  annotations:
    kubernetes.io/service-account.name: $account
EOF
new=$(k create -f "$work/new-secret.yaml" -o 'jsonpath={.metadata.name}' 2>"$work/kubectl.err") \
  || { new=''; fail "cannot create a token Secret in $namespace: $(head -c 300 "$work/kubectl.err")"; }
[[ $new =~ ^$account-token-[a-z0-9]+$ ]] || fail "the cluster named the new token Secret '$new'"

# Reads a token Secret into $work/secret.json, waiting up to 60 seconds for the cluster to fill its
# token in. An error of the API server that may go away (a restart, a timeout) is tried again.
read_secret() { # NAME
  local length
  : >"$work/kubectl.err"
  for _ in $(seq 60); do
    if k --namespace "$namespace" get secret "$1" -o json >"$work/secret.json" 2>"$work/kubectl.err"; then
      length=$(yq -p json -oy '.data.token // "" | length' "$work/secret.json")
      [ "$length" = 0 ] || return 0
    elif grep -qE 'NotFound|Forbidden|Unauthorized|must be logged in' "$work/kubectl.err"; then
      fail "cannot read the Secret $namespace/$1: $(head -c 300 "$work/kubectl.err")"
    fi
    sleep 1
  done
  [ ! -s "$work/kubectl.err" ] || fail "cannot read the Secret $namespace/$1 within 60 seconds: $(head -c 300 "$work/kubectl.err")"
  fail "the cluster gave no token to $namespace/$1 within 60 seconds: is the token controller running?"
}
read_secret "$new"

# --- The kubeconfig -----------------------------------------------------------------------------

kubeconfig_of() { # TOKEN_FILE OUT: the agents' kubeconfig with that token, written by bash alone
  local token
  token=$(<"$1")
  [[ $token =~ ^[A-Za-z0-9._-]+$ ]] || fail "the token of $namespace/$account is not a token"
  printf '%s\n' \
    'apiVersion: v1' \
    'kind: Config' \
    'clusters:' \
    '  - name: factory' \
    '    cluster:' \
    "      server: $server" \
    "      certificate-authority-data: $ca" \
    'users:' \
    "  - name: $account" \
    '    user:' \
    "      token: $token" \
    'contexts:' \
    "  - name: $account" \
    '    context:' \
    '      cluster: factory' \
    "      user: $account" \
    "current-context: $account" >"$2"
}
token_of() { # SECRET_JSON OUT
  yq -p json -oy -r '.data.token' "$1" | base64 -d >"$2"
}
ca=$(yq -p json -oy '.data["ca.crt"] // ""' "$work/secret.json")
[[ $ca =~ ^[A-Za-z0-9+/=]+$ ]] || fail "the Secret $namespace/$new has no ca.crt"
token_of "$work/secret.json" "$work/token"
rm -f "$work/secret.json"
kubeconfig_of "$work/token" "$work/kubeconfig"
rm -f "$work/token"

# Checked with the cluster before it is stored: it reads, and only reads. Only a network error
# means this machine cannot reach the API server at that address (an address of the agents'
# network): then it is not checked, with a warning. Any other error (a certificate the cluster's
# CA does not sign, for example) is an error, its message in $work/can-i.err.
can_i() { # KUBECONFIG ARGS...: yes, no, unauthorized, unreachable or error
  local out
  out=$(kubectl --kubeconfig "$1" --request-timeout 15s auth can-i "${@:2}" 2>&1) || true
  case $out in
    yes*) echo yes ;;
    no*) echo no ;;
    *Unauthorized* | *'must be logged in'*) echo unauthorized ;;
    # kubectl says "Unable to connect" for a certificate it refuses too: an error, not the network.
    *x509:* | *'tls: '* | *certificate*)
      printf '%s' "$out" | head -c 300 >"$work/can-i.err"
      echo error ;;
    *'Unable to connect'* | *'i/o timeout'* | *'connection refused'* | *'no such host'* | *'network is unreachable'* | \
      *'no route to host'* | *'Client.Timeout'* | *'context deadline exceeded'*) echo unreachable ;;
    *)
      printf '%s' "$out" | head -c 300 >"$work/can-i.err"
      echo error ;;
  esac
}
checked=1
case $(can_i "$work/kubeconfig" list pods --all-namespaces) in
  yes) ;;
  unreachable)
    checked=''
    echo "warning: the API server does not answer at $server from this machine: the kubeconfig is not checked." >&2 ;;
  unauthorized) fail "the cluster refuses the new token of $namespace/$account: nothing was changed" ;;
  error) fail "the agents' kubeconfig does not work with $server ($(cat "$work/can-i.err")): is it the API server's address, served with the cluster's CA? Nothing was changed." ;;
  *) fail "the token of $namespace/$account cannot list pods: is agent-reader's ClusterRoleBinding there? Nothing was changed." ;;
esac
if [ -n "$checked" ]; then
  for check in 'get secrets --all-namespaces' 'list secrets --all-namespaces' 'create pods --subresource=exec --all-namespaces' \
    'get pods --subresource=exec --all-namespaces' 'create pods --subresource=attach --all-namespaces' \
    'get pods --subresource=attach --all-namespaces' 'create pods --subresource=portforward --all-namespaces' \
    'get pods --subresource=portforward --all-namespaces' 'create pods --all-namespaces' \
    'delete deployments.apps --all-namespaces' 'create serviceaccounts --subresource=token --all-namespaces'; do
    read -r -a args <<<"$check"
    case $(can_i "$work/kubeconfig" "${args[@]}") in
      no) ;;
      yes) fail "the token of $namespace/$account can ${check%% --all-namespaces}: agent-reader must only read. Nothing was changed." ;;
      *) fail "cannot check that the token of $namespace/$account cannot ${check%% --all-namespaces}: $(cat "$work/can-i.err" 2>/dev/null || echo 'the API server stopped answering'). Nothing was changed." ;;
    esac
  done
  echo "Checked: the agents' kubeconfig lists pods, and can neither read Secrets nor exec, attach, port-forward, create or delete."
fi

# --- Write --------------------------------------------------------------------------------------

base64 -w0 <"$work/kubeconfig" >"$work/value"
rm -f "$work/kubeconfig"
# The CLI reads the value from its file and masks it in what it prints. A write that reports a
# failure may still have been stored (a timeout after the server committed it): read it back
# before the new token is deleted.
if ! infisical secrets set "$key=@$work/value" "${target[@]}" --type shared --silent >/dev/null; then
  if ! read_stored; then
    # Unknown whether it was stored: the new token is kept, with the previous ones.
    unknown=$new
    new=''
    fail "writing $key to the Infisical project $slug failed, and it cannot be read back: the new token $namespace/$unknown is kept, with the previous ones. Run $rerun again once Infisical answers"
  elif cmp -s "$work/value" "$work/stored"; then
    echo "warning: Infisical reported a failure, but $key holds the new kubeconfig: going on." >&2
  else
    fail "writing $key to the Infisical project $slug failed: nothing was changed. Run $rerun again"
  fi
fi
echo "Written to the Infisical project $slug (agents-dev, $environment): $key (server $server, ServiceAccount $namespace/$account)."
kept=$new
new=''

# --- Revoke the previous tokens -----------------------------------------------------------------

# Not when the kubeconfig could not be checked from here: the previous ones stay, in case the new
# one does not work from the agents' network either; the next checked run revokes them.
if [ -z "$checked" ]; then
  echo "The previous tokens are kept, since the new kubeconfig is not checked; once the agents work with it, run $rerun from a machine that reaches $server, or delete them: ${old[*]:-none}."
  exit 0
fi
# Not when another run wrote meanwhile: its token is the one stored, and it revokes the others.
if ! read_stored || [ "$(base64 -d <"$work/stored" 2>/dev/null | yq '.users[0].user.token // ""' 2>/dev/null)" != "$(base64 -d <"$work/value" | yq '.users[0].user.token')" ]; then
  fail "$key no longer holds the token of this run (another run wrote meanwhile?): no previous token was revoked. Run $rerun again"
fi
rm -f "$work/value" "$work/stored"
revoked=() left=()
for name in ${old[@]+"${old[@]}"}; do
  if [ -z "$name" ] || [ "$name" = "$kept" ]; then continue; fi
  # One previous token is kept aside, to check that the cluster refuses it once revoked.
  if [ ! -s "$work/old-token" ] && k --namespace "$namespace" get secret "$name" -o json >"$work/secret.json" 2>/dev/null; then
    token_of "$work/secret.json" "$work/old-token" 2>/dev/null || rm -f "$work/old-token"
    if [ -s "$work/old-token" ] && [[ ! $(<"$work/old-token") =~ ^[A-Za-z0-9._-]+$ ]]; then rm -f "$work/old-token"; fi
    rm -f "$work/secret.json"
  fi
  if k --namespace "$namespace" delete secret "$name" --wait=true >/dev/null 2>"$work/kubectl.err"; then
    revoked+=("$name")
  else
    left+=("$name")
  fi
done
if [ "${#revoked[@]}" -gt 0 ]; then
  echo "Revoked the previous token (${revoked[*]})."
  if [ -s "$work/old-token" ]; then
    kubeconfig_of "$work/old-token" "$work/old-kubeconfig"
    rm -f "$work/old-token"
    # The API server caches a token's authentication for a few seconds: asked again for up to 30.
    refused=''
    for _ in $(seq 10); do
      case $(can_i "$work/old-kubeconfig" list pods --all-namespaces) in
        unauthorized) refused=1; break ;;
        yes | no) sleep 3 ;;
        *) refused=unchecked; break ;;
      esac
    done
    case $refused in
      1) echo "Checked: the previous token is refused." ;;
      unchecked) ;;
      *) fail "a previous token still works 30 seconds after its Secret was deleted: check the Secrets of $namespace by hand" ;;
    esac
    rm -f "$work/old-kubeconfig"
  fi
fi
[ "${#left[@]}" -eq 0 ] \
  || fail "the previous token Secrets ${left[*]} could not be deleted: they stay valid until you delete them (kubectl -n $namespace delete secret ...)"
echo "The agents' machine reads the new one from Infisical at its next start (or when it reads it again)."
