#!/usr/bin/env bash
# technocomplex forge init: bring an instance's forge from "turned on" to "running, with its
# secrets and its tokens", in one guided run. Runs in the toolbox image through toolbox-env.sh (the owner's Infisical session,
# the kubeconfig), with /tmp on a tmpfs.
#
# Usage: forge-init.sh INSTANCE_DIR FACTORY_CLONE [--timeout SECONDS]
#
#   INSTANCE_DIR       the instance repository
#   FACTORY_CLONE      the ai-factory clone of the command
#   --timeout SECONDS  how long to wait for the Applications (default 1800)
#
# Each step is skipped when it is already done, so running it again only does what is left:
#   1. secrets: forge-secrets.sh --without-backup writes the forge's secrets that are missing from
#      the store; it generates them all and asks nothing but the Infisical login when no session is
#      kept, and whether to show the new values to copy into KeePass when it wrote some;
#   2. the forge: the ExternalSecrets of the forge's namespaces are refreshed (so that new secrets
#      are read now, not at the next refresh); with the `keda` Application on (unless the instance
#      keeps the runner in `mode: cronJob`), Forgejo Synced and Healthy, then the runner scaler's
#      token (forge-accounts.sh --runner-scaler-only) and a second refresh; then the Applications
#      forgejo and forgejo-runner must be Synced and Healthy, and buildkit too when it is turned on
#      (optional since the runner has its own Docker daemon);
#   3. tokens: forge-accounts.sh issues the tokens that are missing, once the forge-config
#      Application (the accounts) is turned on; skipped before that. It asks for the GitHub tokens
#      of the mirrors and of Renovate when they are missing (Enter skips them).
# Then a short summary: what is done, what failed, and the one next action.
#
# No backup (owner, 2026-12-28): the forge's backup and restore test are not set up for now (a
# separate transformation brings K8up later), so this command neither needs nor checks them.
set -euo pipefail
shopt -s inherit_errexit

[ "$#" -ge 2 ] || { echo "usage: forge-init.sh INSTANCE_DIR FACTORY_CLONE [--timeout SECONDS]" >&2; exit 2; }
instance=$1 factory_clone=$2
shift 2
timeout=1800
while [ "$#" -gt 0 ]; do
  case $1 in
    --timeout)
      [[ ${2:-} =~ ^[0-9]+$ ]] || { echo "error: --timeout takes a number of seconds" >&2; exit 2; }
      timeout=$2
      shift 2 ;;
    *) echo "usage: technocomplex forge init [--timeout SECONDS]" >&2; exit 2 ;;
  esac
done
context=${TECHNOCOMPLEX_CONTEXT:-}
scripts=$factory_clone/technocomplex/scripts
# Seconds between two checks while waiting (the tests make it shorter).
poll=${TECHNOCOMPLEX_POLL:-10}
argocd=argocd forge=forgejo
forge_apps=(forgejo forgejo-runner)
# Waited for only when the instance turns them on.
optional_apps=(buildkit)

k() { kubectl ${context:+--context "$context"} "$@"; }
step() { printf '\n==> %s\n' "$*"; }

# The summary: one line per step, and the first failure's next action.
summary=() next=''
done_() { summary+=("done     $*"); }
skipped() { summary+=("skipped  $*"); }
failed() { # WHAT NEXT
  summary+=("FAILED   $1")
  [ -n "$next" ] || next=$2
}
finish() {
  printf '\n==> Summary\n'
  printf '  %s\n' "${summary[@]}"
  if [ -n "$next" ]; then
    printf '\nNext: %s\n' "$next"
    exit 1
  fi
  printf '\nThe forge is ready: it runs, with its secrets and the tokens of the accounts that are on.\n'
  exit 0
}

# Whether an Application exists, and whether it is Synced and Healthy ("ok"), else its state.
app_state() { # NAME
  local json
  json=$(k --namespace "$argocd" get applications.argoproj.io "$1" --ignore-not-found -o json) || return 1
  if [ -z "$json" ]; then
    echo missing
    return 0
  fi
  yq -p json -oy '(.status.sync.status // "?") + " " + (.status.health.status // "?")' <<<"$json" \
    | sed 's/^Synced Healthy$/ok/'
}

# --- 1. Secrets ------------------------------------------------------------------------------------

step "1/3 The forge's secrets in the store (only the missing ones)"
if bash "$scripts/forge-secrets.sh" "$instance" "$factory_clone" --without-backup; then
  done_ "secrets: every forge secret is in the store"
else
  failed "secrets" "fix the error above, then run technocomplex forge init again"
  finish
fi

# --- 2. The forge ------------------------------------------------------------------------------------

step "2/3 The forge running, with its secrets"
missing=()
for app in "${forge_apps[@]}"; do
  state=$(app_state "$app") || { failed "the forge: cannot read the Applications" "check the cluster (technocomplex doctor), then run technocomplex forge init again"; finish; }
  [ "$state" != missing ] || missing+=("$app")
done
for app in "${optional_apps[@]}"; do
  state=$(app_state "$app") || { failed "the forge: cannot read the Applications" "check the cluster (technocomplex doctor), then run technocomplex forge init again"; finish; }
  [ "$state" = missing ] || forge_apps+=("$app")
done
if [ "${#missing[@]}" -gt 0 ]; then
  failed "the forge: not turned on (no Application ${missing[*]})" \
    "turn the forge on in the instance repository (applications.<name>.enabled=true for ${missing[*]}, ai-factory docs/forge.md, Turn it on), merge, then run technocomplex forge init again"
  finish
fi
deadline=$((SECONDS + timeout))
wait_apps() { # APP...: until each is Synced and Healthy, or the deadline
  local app state pending
  echo "Waiting for $* to be Synced and Healthy (up to $((deadline - SECONDS))s)."
  while :; do
    pending=()
    for app in "$@"; do
      state=$(app_state "$app" || echo '? ?')
      [ "$state" = ok ] || pending+=("$app ($state)")
    done
    [ "${#pending[@]}" -gt 0 ] || return 0
    if [ "$SECONDS" -ge "$deadline" ]; then
      printf '  not ready: %s\n' "${pending[@]}" >&2
      failed "the forge: not ready after ${timeout}s (${pending[*]})" \
        "see why with kubectl -n $argocd get applications and kubectl -n $forge get externalsecrets (a secret not synced yet shows there), then run technocomplex forge init again"
      finish
    fi
    sleep "$poll"
  done
}
# New secrets are read now rather than at the next refresh of each ExternalSecret.
refresh_secrets() {
  local ns stamp
  stamp=$(date +%s)
  for ns in forgejo forgejo-runner buildkit; do
    if [ -n "$(k get namespace "$ns" --ignore-not-found -o name)" ]; then
      k --namespace "$ns" annotate externalsecrets.external-secrets.io --all "force-sync=$stamp" --overwrite >/dev/null || true
    fi
  done
}
refresh_secrets
# With KEDA on, the runner's scaler reads the CI queue with a token of Forgejo's admin, which only a
# running Forgejo can issue, and the runner's Application is not Healthy without it: Forgejo first,
# then that token, then the rest. Not without KEDA (unless the instance sets `mode: keda`), nor
# when the instance keeps the runner in its fallback mode: neither needs the token.
mode=''
[ ! -f "$instance/values/forgejo-runner/values.yaml" ] || mode=$(yq '.mode // ""' "$instance/values/forgejo-runner/values.yaml")
keda=$(app_state keda) || { failed "the forge: cannot read the Applications" "check the cluster (technocomplex doctor), then run technocomplex forge init again"; finish; }
if [ "$mode" = keda ] || { [ "$keda" != missing ] && [ "$mode" != cronJob ]; }; then
  wait_apps forgejo
  if ! bash "$scripts/forge-accounts.sh" "$instance" "$factory_clone" --runner-scaler-only; then
    failed "the forge: the runner scaler's token" "fix the error above, then run technocomplex forge init again"
    finish
  fi
  refresh_secrets
fi
wait_apps "${forge_apps[@]}"
done_ "the forge: ${forge_apps[*]} Synced and Healthy"

# --- 3. Tokens --------------------------------------------------------------------------------------

step "3/3 The forge tokens of the accounts (only the missing ones)"
state=$(app_state forge-config || echo '? ?')
if [ "$state" = missing ]; then
  echo "The accounts are not turned on yet (no Application forge-config): their tokens come once they are."
  skipped "tokens: the accounts are not turned on yet (forge-config, step 8 of the migration)"
elif bash "$scripts/forge-accounts.sh" "$instance" "$factory_clone"; then
  done_ "tokens: every forge token is in the store (GitHub tokens: as typed or skipped)"
else
  failed "tokens" "fix the error above, then run technocomplex forge init again"
fi

finish
