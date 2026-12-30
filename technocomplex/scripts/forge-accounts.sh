#!/usr/bin/env bash
# technocomplex forge-accounts: issue the forge tokens of the factory's accounts and store them in
# Infisical, with the owner's own Infisical login (docs/forge.md, "Accounts and protections"). Runs
# in the toolbox image, called by `technocomplex forge-accounts`, with /tmp on a tmpfs (HOME, the
# Infisical session and every token live there and go away with the container), the instance
# repository and the ai-factory clone mounted read-only, and the cluster's kubeconfig mounted
# read-only (KUBECONFIG; its context in TECHNOCOMPLEX_CONTEXT, empty for the current one).
#
# Usage: forge-accounts.sh INSTANCE_DIR FACTORY_CLONE [--github-only | --runner-scaler-only] [--replace NAME]...
#
#   INSTANCE_DIR    the instance repository
#   FACTORY_CLONE   the ai-factory clone of the command
#   --github-only   only the GitHub tokens: no forge token is issued, no cluster is needed
#                   (technocomplex forge migrate runs it so)
#   --runner-scaler-only
#                   only the runner scaler's token, which needs no account of forge-config
#                   (technocomplex forge init runs it so, before it waits for the runner)
#   --replace NAME  dev, ops, renovate, forge-mcp or runner-scaler: issue that forge token again (the previous one stops
#                   working at once); MIRROR, READ or RENOVATE_GITHUB: type that GitHub token
#                   again. Without it, a key that exists is never overwritten.
#
# What it writes, each key only when missing (or replaced):
#   issued  FORGE_DEV_TOKEN (Infisical project agents-dev), FORGE_OPS_TOKEN (agents-ops) and
#           RENOVATE_FORGE_TOKEN and FORGE_MCP_TOKEN (platform): the tokens of the forge accounts that ai-factory's
#           forge-config creates; FORGEJO_RUNNER_SCALER_TOKEN (platform): the forge admin's own
#           read:organization token, with which KEDA reads the CI queue. All issued by ai-factory's scripts/forge/forge-tokens.py (in
#           FACTORY_CLONE, the same version as this script) with the scopes of each role, through Forgejo's API
#           reached with `kubectl port-forward`, as the forge's admin (FORGEJO_ADMIN_USERNAME and
#           FORGEJO_ADMIN_PASSWORD, read from the project platform);
#   asked   FORGE_MIRROR_GITHUB_TOKEN, FORGE_GITHUB_READ_TOKEN and RENOVATE_GITHUB_COM_TOKEN
#           (platform): GitHub tokens the owner creates on GitHub as the prompt says (page and
#           permissions) and types here (not shown); an empty answer skips one for now.
# No value is ever printed. None of these needs a KeePass copy: the forge and GitHub issue them
# again.
#
# The Infisical projects come from the instance repository's values/secret-stores/values.yaml
# (platform) and values/forge-config/tokens.yaml (the agents' projects), the account names from its
# values/forge-config/values.yaml (ai-factory's defaults otherwise); factory.yaml from step 3 of the
# migration.
set -euo pipefail
shopt -s inherit_errexit
umask 077

fail() {
  echo "error: $*" >&2
  exit 1
}

usage="usage: technocomplex [--kubeconfig PATH] [--context NAME] forge-accounts [--github-only | --runner-scaler-only] [--replace NAME]..."
[ "$#" -ge 2 ] || fail "usage: forge-accounts.sh INSTANCE_DIR FACTORY_CLONE [ARGS...]"
instance=$1 factory_clone=$2
shift 2
stores=$instance/values/secret-stores/values.yaml
token_stores=$instance/values/forge-config/tokens.yaml
forge_values=$instance/values/forge-config/values.yaml
mirrors=$instance/values/forge-config/mirrors.yaml
# --runner-scaler-only reads the platform project only: the agents' projects need not exist yet.
needed=("$stores" "$token_stores")
for arg in "$@"; do [ "$arg" != --runner-scaler-only ] || needed=("$stores"); done
for file in "${needed[@]}"; do
  [ -f "$file" ] || fail "the instance repository has no ${file#"$instance"/}: where are the Infisical projects?"
done
# Empty when technocomplex found no readable kubeconfig: only the GitHub tokens are written then.
kubeconfig=${KUBECONFIG:-}
context=${TECHNOCOMPLEX_CONTEXT:-}

# ai-factory's token issuer, from the same clone as this script.
issuer=$factory_clone/scripts/forge/forge-tokens.py
[ -f "$issuer" ] || fail "$issuer is missing: update the command (technocomplex update)"

# role, Infisical key, store (a key of $token_stores, or platform).
forge_tokens=(
  "dev FORGE_DEV_TOKEN agents-dev"
  "ops FORGE_OPS_TOKEN agents-ops"
  "renovate RENOVATE_FORGE_TOKEN platform"
  "forge-mcp FORGE_MCP_TOKEN platform"
  "runner-scaler FORGEJO_RUNNER_SCALER_TOKEN platform"
)
github_keys=(FORGE_MIRROR_GITHUB_TOKEN FORGE_GITHUB_READ_TOKEN RENOVATE_GITHUB_COM_TOKEN)

replace=() github_only='' scaler_only=''
while [ "$#" -gt 0 ]; do
  case $1 in
    --github-only) github_only=1; shift ;;
    --runner-scaler-only) scaler_only=1; shift ;;
    --replace)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then fail "$1 needs a value
$usage"; fi
      case $2 in
        dev | ops | renovate | forge-mcp | runner-scaler | MIRROR | READ | RENOVATE_GITHUB) replace+=("$2") ;;
        *) fail "--replace takes dev, ops, renovate, forge-mcp, runner-scaler, MIRROR, READ or RENOVATE_GITHUB" ;;
      esac
      shift 2 ;;
    *) fail "$usage" ;;
  esac
done
[ -z "$context" ] || [[ $context =~ ^[A-Za-z0-9@._:/-]+$ ]] || fail "--context: not a context name"
[ -z "$github_only" ] || [ -z "$scaler_only" ] || fail "--github-only and --runner-scaler-only exclude each other"
if [ -n "$scaler_only" ]; then
  # No GitHub token is asked, and no account of forge-config is needed.
  forge_tokens=("runner-scaler FORGEJO_RUNNER_SCALER_TOKEN platform")
  github_keys=()
fi
# The advice when a run stops: a replaced token is revoked as soon as it is issued, so a run that
# replaced one must be run again with the same options.
rerun="technocomplex forge-accounts${github_only:+ --github-only}${scaler_only:+ --runner-scaler-only}${replace[*]:+ --replace ${replace[*]// / --replace }}"
in_list() {
  local item=$1
  shift
  local x
  for x in "$@"; do [ "$x" != "$item" ] || return 0; done
  return 1
}

# --- Settings ---------------------------------------------------------------------------------------

domain=$(yq '.infisical.hostAPI // ""' "$stores")
[[ $domain =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || fail "infisical.hostAPI of $stores is not an https URL"
# store -> "slug environment"
declare -A store_slug store_env
store_slug[platform]=$(yq '.stores.platform.infisical.projectSlug // ""' "$stores")
store_env[platform]=$(yq '.stores.platform.infisical.environmentSlug // ""' "$stores")
for store in agents-dev agents-ops; do
  [ -f "$token_stores" ] || continue
  store_slug[$store]=$(STORE=$store yq '.projects[strenv(STORE)].projectSlug // ""' "$token_stores")
  store_env[$store]=$(STORE=$store yq '.projects[strenv(STORE)].environmentSlug // "prod"' "$token_stores")
done
# The projects this run reads: the GitHub tokens live in the platform's only.
used_stores=(platform agents-dev agents-ops)
[ -z "$github_only$scaler_only" ] || used_stores=(platform)
for store in "${used_stores[@]}"; do
  [[ ${store_slug[$store]} =~ ^[a-z0-9-]+$ ]] \
    || fail "no Infisical project slug for $store yet: create the project and put its slug in values/secret-stores/values.yaml or values/forge-config/tokens.yaml (docs/runbook-forge-accounts.md, step 1)"
  [[ ${store_env[$store]} =~ ^[a-z0-9-]+$ ]] || fail "the environment slug of $store is not a slug"
done
username() { # ROLE: the account's name in values/forge-config/values.yaml, or ai-factory's default
  local name
  name=$(ROLE=$1 yq '.accounts[strenv(ROLE)].username // ""' "$forge_values" 2>/dev/null || true)
  name=${name:-$1}
  [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,38}$ ]] || fail "the account name of $1 is not a Forgejo name"
  printf '%s' "$name"
}

# --- Where plaintext may live -------------------------------------------------------------------

# FORGE_ACCOUNTS_TEST is set by test/technocomplex/forge-accounts.sh only, whose stubs hold no real value.
on_tmpfs() {
  [ -n "${FORGE_ACCOUNTS_TEST:-}" ] && return 0
  case $(realpath -m "$1") in
    /tmp | /tmp/*) [ "$(stat -f -c %T /tmp)" = tmpfs ] ;;
    *) return 1 ;;
  esac
}
on_tmpfs "$HOME" || fail "HOME must be on a tmpfs /tmp: run it through technocomplex forge-accounts"
work=$(mktemp -d /tmp/forge-accounts.XXXXXX)
on_tmpfs "$work" || fail "$work must be on the tmpfs /tmp"
forward=''
cleanup() {
  [ -z "$forward" ] || kill "$forward" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
export INFISICAL_DISABLE_TELEMETRY=1
tty=
if [ -t 0 ] && [ -t 1 ]; then tty=1; fi

# --- The owner's Infisical login, and the project IDs ------------------------------------------

if ! infisical login status --domain "$domain" >/dev/null 2>&1; then
  [ -n "$tty" ] || fail "the Infisical login is asked in the terminal: run in a terminal"
  echo "Log in to Infisical ($domain) with your own account: the session stays in this container."
  echo "With the browser login, open the address it prints on this machine (it answers on 127.0.0.1)."
  infisical login --domain "$domain" || fail "the Infisical login failed: nothing was written"
fi
token=$(infisical user get token --plain --domain "$domain") || fail "cannot read the Infisical session"
printf 'Authorization: Bearer %s\n' "$token" >"$work/auth-header"
unset token
declare -A store_id
for store in "${used_stores[@]}"; do
  curl -sSf --retry 3 -H "@$work/auth-header" -o "$work/project.json" \
    "$domain/api/v1/projects/slug/${store_slug[$store]}" \
    || fail "cannot find the Infisical project ${store_slug[$store]} ($store): does it exist, and is your account a member?"
  store_id[$store]=$(yq -p json -oy '.id // ""' "$work/project.json")
  [[ ${store_id[$store]} =~ ^[A-Za-z0-9-]+$ ]] || fail "no project ID for the slug ${store_slug[$store]}"
done
rm -f "$work/auth-header" "$work/project.json"
target() { # STORE
  printf '%s\n' --domain "$domain" --projectId "${store_id[$1]}" --env "${store_env[$1]}" --path /
}

# The keys of each project, read again before writing: only their names are used, except the
# admin login of the forge.
read_store() { # STORE
  local args
  mapfile -t args < <(target "$1")
  infisical export "${args[@]}" --silent --expand=false --include-imports=false --format json \
    >"$work/export-$1.json" || fail "cannot read the Infisical project ${store_slug[$1]} ($1)"
  [ "$(yq -p json -oy 'type' "$work/export-$1.json" 2>/dev/null)" = '!!seq' ] \
    || fail "the Infisical export of ${store_slug[$1]} is not a JSON array: nothing was written"
}
exists() { # STORE KEY
  local count
  count=$(NAME=$2 yq -p json -oy '[.[] | select(.key == strenv(NAME))] | length' "$work/export-$1.json")
  [[ $count =~ ^[0-9]+$ ]] || fail "cannot read the keys of the Infisical export"
  [ "$count" != 0 ]
}
read_all() { for store in "${used_stores[@]}"; do read_store "$store"; done; }
read_all

# --- What to write ------------------------------------------------------------------------------

mkdir "$work/values"
new_platform=() new_agents_dev=() new_agents_ops=()
put() { # STORE KEY: the value is in $work/values/KEY
  case $1 in
    platform) new_platform+=("$2") ;;
    agents-dev) new_agents_dev+=("$2") ;;
    agents-ops) new_agents_ops+=("$2") ;;
  esac
}

# The GitHub tokens, typed by the owner (not shown): asked only when missing or replaced, and
# before any forge token is issued, so that a mistyped one costs no issued token.
ask() { # PROMPT VAR
  local value=''
  [ -z "$tty" ] || printf '%s' "$1" >&2
  IFS= read -r -s value || [ -n "$value" ] || true
  [ -z "$tty" ] || echo >&2
  [[ ! $value =~ [[:cntrl:][:space:]] ]] || fail "the value has a space or a control character: nothing was written"
  printf -v "$2" '%s' "$value"
}
# The GitHub owner of the mirrors, named in the instructions (values/forge-config/mirrors.yaml).
github_owner=''
[ ! -f "$mirrors" ] || github_owner=$(yq '.github.owner // ""' "$mirrors")
[[ $github_owner =~ ^[A-Za-z0-9-]+$ ]] || github_owner='the GitHub organization of the mirrors'
new_token=https://github.com/settings/personal-access-tokens/new
# How to create each GitHub token, shown before its prompt.
instructions() { # KEY
  case $1 in
    FORGE_MIRROR_GITHUB_TOKEN)
      printf '%s\n' '' "The mirrors' GitHub token: it pushes the forge's repositories to their GitHub mirrors." \
        "Create it at $new_token" \
        "  Token name:         forge mirror" \
        "  Resource owner:     $github_owner" \
        "  Expiration:         the longest allowed (renew: technocomplex forge-accounts --replace MIRROR)" \
        "  Repository access:  Only select repositories: every repository that moves to the forge" \
        "  Permissions:        Repository permissions: Contents: Read and write, Workflows: Read and write" \
        "                      (GitHub adds Metadata: Read-only); nothing else" ;;
    FORGE_GITHUB_READ_TOKEN)
      printf '%s\n' '' "The read-only GitHub token: Forgejo's migration reads the repositories with it (code, issues," \
        "pull requests, labels, milestones, releases); technocomplex forge-rescue reads the mirrors with it later." \
        "Create it at $new_token" \
        "  Token name:         forge read" \
        "  Resource owner:     $github_owner" \
        "  Expiration:         the longest allowed (renew: technocomplex forge-accounts --replace READ)" \
        "  Repository access:  Only select repositories: the same repositories as the mirrors' token" \
        "  Permissions:        Repository permissions: Contents: Read-only, Issues: Read-only," \
        "                      Pull requests: Read-only (GitHub adds Metadata: Read-only); nothing else" ;;
    RENOVATE_GITHUB_COM_TOKEN)
      printf '%s\n' '' "Renovate's GitHub token: release notes and public presets, read-only." \
        "Create it at $new_token" \
        "  Token name:         renovate" \
        "  Resource owner:     your own account" \
        "  Repository access:  Public repositories; no permission" ;;
  esac
}
skipped=()
for key in "${github_keys[@]}"; do
  case $key in
    FORGE_MIRROR_GITHUB_TOKEN) name=MIRROR prompt="The mirrors' GitHub token (Enter skips): " ;;
    FORGE_GITHUB_READ_TOKEN) name=READ prompt="The read-only GitHub token (Enter skips): " ;;
    RENOVATE_GITHUB_COM_TOKEN) name=RENOVATE_GITHUB prompt="Renovate's GitHub token (Enter skips): " ;;
  esac
  if ! in_list "$name" "${replace[@]}" && exists platform "$key"; then continue; fi
  [ -z "$tty" ] || instructions "$key" >&2
  ask "$prompt" answer
  if [ -z "$answer" ]; then
    skipped+=("$key")
    continue
  fi
  [[ $answer =~ ^(github_pat_[A-Za-z0-9_]{20,255}|ghp_[A-Za-z0-9]{36})$ ]] \
    || fail "$key: not a GitHub token (github_pat_... or ghp_...): nothing was written"
  printf '%s' "$answer" >"$work/values/$key"
  unset answer
  put platform "$key"
done

roles=()
for entry in "${forge_tokens[@]}"; do
  [ -z "$github_only" ] || break
  read -r role key store <<<"$entry"
  if in_list "$role" "${replace[@]}" || ! exists "$store" "$key"; then roles+=("$role"); fi
done

if [ "${#roles[@]}" -gt 0 ] && { [ -z "$kubeconfig" ] || [ ! -r "$kubeconfig" ]; }; then
  # The scaler's token is all that run is for: without the cluster, it fails.
  [ -z "$scaler_only" ] || fail "no kubeconfig: the runner scaler's token cannot be issued (give the cluster's with --kubeconfig)"
  echo "No kubeconfig: the forge tokens of ${roles[*]} are not issued this time (give the cluster's with --kubeconfig)."
  skipped+=("${roles[@]}")
  roles=()
fi
if [ "${#roles[@]}" -gt 0 ]; then
  # Never issue a token whose key was stored meanwhile by another run: issuing it would revoke it.
  issued_before=("${roles[@]}")
  read_all
  for entry in "${forge_tokens[@]}"; do
    read -r role key store <<<"$entry"
    if in_list "$role" "${issued_before[@]}" && ! in_list "$role" "${replace[@]}" && exists "$store" "$key"; then
      fail "$key was stored in Infisical during this run: nothing was issued nor written. Run $rerun again."
    fi
  done
  # The forge's admin login, from the project platform (written by technocomplex forge-secrets).
  for key in FORGEJO_ADMIN_USERNAME FORGEJO_ADMIN_PASSWORD; do
    exists platform "$key" || fail "$key is not in the Infisical project ${store_slug[platform]}: run technocomplex forge-secrets first"
    NAME=$key yq -p json -oy -r '.[] | select(.key == strenv(NAME)) | .value' "$work/export-platform.json" \
      | tr -d '\n' >"$work/$key"
  done
  echo "Issuing the forge tokens of: ${roles[*]} (through kubectl port-forward to Forgejo's API)."
  kubectl_args=(--kubeconfig "$kubeconfig")
  [ -z "$context" ] || kubectl_args+=(--context "$context")
  kubectl "${kubectl_args[@]}" --namespace forgejo port-forward --address 127.0.0.1 service/forgejo-http :3000 \
    >"$work/forward.log" 2>&1 &
  forward=$!
  port=''
  for _ in $(seq 60); do
    port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$work/forward.log" | head -n 1)
    [ -z "$port" ] || break
    kill -0 "$forward" 2>/dev/null || break
    sleep 0.5
  done
  [ -n "$port" ] || fail "kubectl port-forward to Forgejo failed: $(head -c 300 "$work/forward.log")"
  mkdir "$work/tokens"
  # The forge MCP server's account came with a later version than the others: until forge-config
  # has created it, its token is skipped (and issued by the next run), unless it is asked for.
  args=()
  in_list forge-mcp "${replace[@]}" || args+=(--optional forge-mcp)
  for role in "${roles[@]}"; do
    # The scaler's token is the admin's own: forge-tokens.py takes no account name for it.
    if [ "$role" = runner-scaler ]; then args+=("$role"); else args+=("$role=$(username "$role")"); fi
  done
  # The admin login goes through the environment of this one process, never on a command line.
  FORGEJO_ADMIN_USERNAME=$(cat "$work/FORGEJO_ADMIN_USERNAME") FORGEJO_ADMIN_PASSWORD=$(cat "$work/FORGEJO_ADMIN_PASSWORD") \
    python3 -I "$issuer" --url "http://127.0.0.1:$port" --out "$work/tokens" "${args[@]}" \
    || fail "issuing the forge tokens failed: nothing was written to Infisical. Run $rerun again."
  rm -f "$work/FORGEJO_ADMIN_USERNAME" "$work/FORGEJO_ADMIN_PASSWORD"
  kill "$forward" 2>/dev/null || true
  forward=''
  for entry in "${forge_tokens[@]}"; do
    read -r role key store <<<"$entry"
    in_list "$role" "${roles[@]}" || continue
    if [ "$role" = forge-mcp ] && [ ! -e "$work/tokens/$role" ] && ! in_list forge-mcp "${replace[@]}"; then
      echo "warning: the forge account of forge-mcp does not exist yet: $key is not issued; run technocomplex forge-accounts again once forge-config has created it." >&2
      continue
    fi
    [[ $(cat "$work/tokens/$role") =~ ^[0-9a-f]{40}$ ]] || fail "no token was issued for $role"
    mv "$work/tokens/$role" "$work/values/$key"
    put "$store" "$key"
  done
fi

# --- Write ------------------------------------------------------------------------------------------

total=$((${#new_platform[@]} + ${#new_agents_dev[@]} + ${#new_agents_ops[@]}))
if [ "$total" -gt 0 ]; then
  # Never overwrite a GitHub token stored meanwhile by someone else, unless it is replaced: that
  # one is left out, with a warning. The forge tokens are written whatever happened: the ones just
  # issued are the only valid ones (issuing revoked the previous ones).
  read_all
  kept=()
  for key in "${new_platform[@]}"; do
    case $key in
      FORGE_MIRROR_GITHUB_TOKEN) name=MIRROR ;;
      FORGE_GITHUB_READ_TOKEN) name=READ ;;
      RENOVATE_GITHUB_COM_TOKEN) name=RENOVATE_GITHUB ;;
      *) kept+=("$key"); continue ;;
    esac
    if exists platform "$key" && ! in_list "$name" "${replace[@]}"; then
      echo "warning: $key was stored in Infisical during this run: the one typed here is not written." >&2
      continue
    fi
    kept+=("$key")
  done
  new_platform=("${kept[@]}")
  for store in "${used_stores[@]}"; do
    case $store in
      platform) keys=("${new_platform[@]}") ;;
      agents-dev) keys=("${new_agents_dev[@]}") ;;
      agents-ops) keys=("${new_agents_ops[@]}") ;;
    esac
    [ "${#keys[@]}" -gt 0 ] || continue
    args=()
    for key in "${keys[@]}"; do args+=("$key=@$work/values/$key"); done
    mapfile -t where < <(target "$store")
    # The CLI reads each value from its file and masks the values in what it prints.
    infisical secrets set "${args[@]}" "${where[@]}" --type shared --silent >/dev/null \
      || fail "writing to the Infisical project ${store_slug[$store]} failed: run $rerun again"
    echo "Written to the Infisical project ${store_slug[$store]} ($store): ${keys[*]}"
  done
  rm -rf "$work/values"
else
  if [ -n "$github_only" ]; then
    echo "Nothing to write: the GitHub tokens are already in Infisical."
  elif [ -n "$scaler_only" ]; then
    echo "Nothing to write: the runner scaler's token is already in Infisical."
  else
    echo "Nothing to write: every forge token and GitHub token is already in Infisical."
  fi
fi
if [ "${#skipped[@]}" -gt 0 ]; then
  if [ -n "$github_only" ]; then
    echo "Skipped: ${skipped[*]}. Run the command again once the GitHub tokens exist."
  else
    echo "Skipped: ${skipped[*]}. Run technocomplex forge-accounts again once the GitHub tokens exist, with the kubeconfig for the forge tokens."
  fi
fi
