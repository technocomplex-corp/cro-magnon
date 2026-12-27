#!/usr/bin/env bash
# technocomplex forge migrate: move the instance's repositories from GitHub to the forge, one at a
# time, and make each GitHub repository its mirror (step 9 of the migration, docs/forge.md,
# "Repositories move"). Runs in the toolbox image through toolbox-env.sh (the owner's Infisical
# session, the kubeconfig), with /tmp on a tmpfs, called by `technocomplex forge migrate`.
#
# Usage: forge-migrate.sh INSTANCE_DIR FACTORY_CLONE (--all | REPO...) [--resync] [--dry-run]
#
#   --all      every repository of the instance's values/forge-config/mirrors.yaml, in its order
#   REPO...    only these (each must be in that file), in the file's order
#   --resync   also take the repositories already on the forge: imported again when the forge copy
#              has nothing of its own, else kept; their mirror, ruleset and protections set again
#   --dry-run  says what would be done; changes nothing (asks no token)
#
# For each repository, in order (a repository that fails its import, ruleset or mirror is reported
# and the run goes on with the next, which do not depend on it; a failure of the protections, which
# the accounts' CronJob applies to every repository, stops the run):
#   1. imports it with Forgejo's migration from GitHub (code, issues, pull requests, labels,
#      milestones, releases) into the forge's organization (scripts/forge/forge-migrate.py of the
#      same clone); a repository already on the forge is left untouched, unless --resync;
#   2. its push mirror to GitHub: every branch and tag, whether the repository is public or
#      private;
#   3. its protections: runs the accounts' CronJob (forge-config) now and checks the default branch
#      is protected;
#   before 2, its GitHub ruleset (public repositories, or every one when the plan has them on
#      private ones): only the mirror identity pushes; the rulesets of before the forge, whose
#      required checks would refuse the mirror's pushes, are deleted. Written with a GitHub admin
#      token asked before the first repository, for this run only, never stored.
# Then a summary: one line per repository and step, and the next actions.
#
# The GitHub tokens come from the store (platform project): FORGE_MIRROR_GITHUB_TOKEN and
# FORGE_GITHUB_READ_TOKEN, asked first by forge-accounts.sh --github-only when missing, with the
# page and the permissions to create them. The forge's admin login comes from the same project.
set -euo pipefail
shopt -s inherit_errexit
umask 077

fail() {
  echo "error: $*" >&2
  exit 1
}

usage="usage: technocomplex forge migrate (--all | REPO...) [--resync] [--dry-run]"
[ "$#" -ge 2 ] || fail "usage: forge-migrate.sh INSTANCE_DIR FACTORY_CLONE (--all | REPO...) [--resync] [--dry-run]"
instance=$1 factory_clone=$2
shift 2
all='' resync='' dry_run='' wanted=()
while [ "$#" -gt 0 ]; do
  case $1 in
    --all) all=1 ;;
    --resync) resync=1 ;;
    --dry-run) dry_run=1 ;;
    -*) fail "unknown option $1
$usage" ;;
    *) wanted+=("$1") ;;
  esac
  shift
done
if [ -n "$all" ] && [ "${#wanted[@]}" -gt 0 ]; then fail "give --all or repositories, not both
$usage"; fi
if [ -z "$all" ] && [ "${#wanted[@]}" -eq 0 ]; then fail "which repositories? --all, or their names
$usage"; fi

scripts=$factory_clone/technocomplex/scripts
mover=$factory_clone/scripts/forge/forge-migrate.py
[ -f "$mover" ] || fail "$mover is missing: update the command (technocomplex update)"
stores=$instance/values/secret-stores/values.yaml
forge_values=$instance/values/forge-config/values.yaml
mirrors=$instance/values/forge-config/mirrors.yaml
context=${TECHNOCOMPLEX_CONTEXT:-}
poll=${TECHNOCOMPLEX_POLL:-5}
k() { kubectl ${context:+--context "$context"} "$@"; }
step() { printf '\n==> %s\n' "$*"; }

# --- The instance's settings --------------------------------------------------------------------

[ -f "$mirrors" ] || fail "the instance repository has no values/forge-config/mirrors.yaml: it lists the
repositories to move, in order, and the GitHub owner of their mirrors (docs/forge.md, Repositories move):
  github:
    owner: example-org
  repositories: [project-a, project-b, factory, instance]"
github_owner=$(yq '.github.owner // ""' "$mirrors")
[[ $github_owner =~ ^[A-Za-z0-9-]+$ ]] || fail "github.owner of values/forge-config/mirrors.yaml is not a GitHub name"
rulesets_on_private=$(yq '.github.rulesetsOnPrivate // false' "$mirrors")
case $rulesets_on_private in true | false) ;; *) fail "github.rulesetsOnPrivate of mirrors.yaml is true or false" ;; esac
mapfile -t listed < <(yq '.repositories // [] | .[]' "$mirrors")
[ "${#listed[@]}" -gt 0 ] || fail "values/forge-config/mirrors.yaml lists no repository"
for repo in "${listed[@]}"; do
  [[ $repo =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || fail "$repo in mirrors.yaml is not a repository name"
done
org=''
[ ! -f "$forge_values" ] || org=$(yq '.organization.name // ""' "$forge_values")
org=${org:-$(yq '.organization.name' "$factory_clone/charts/forge-config/values.yaml")}
[[ $org =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || fail "the forge's organization name is not a name: $org"

in_list() {
  local item=$1 x
  shift
  for x in "$@"; do [ "$x" != "$item" ] || return 0; done
  return 1
}
repos=()
if [ -n "$all" ]; then
  repos=("${listed[@]}")
else
  for repo in "${wanted[@]}"; do
    in_list "$repo" "${listed[@]}" || fail "$repo is not in values/forge-config/mirrors.yaml: add it there first (in its place in the order)"
  done
  for repo in "${listed[@]}"; do
    if in_list "$repo" "${wanted[@]}"; then repos+=("$repo"); fi
  done
fi

# --- Where plaintext may live -------------------------------------------------------------------

# FORGE_ACCOUNTS_TEST is set by the tests only, whose stubs hold no real value.
on_tmpfs() {
  [ -n "${FORGE_ACCOUNTS_TEST:-}" ] && return 0
  case $(realpath -m "$1") in
    /tmp | /tmp/*) [ "$(stat -f -c %T /tmp)" = tmpfs ] ;;
    *) return 1 ;;
  esac
}
on_tmpfs "$HOME" || fail "HOME must be on a tmpfs /tmp: run it through technocomplex forge migrate"
work=$(mktemp -d /tmp/forge-migrate.XXXXXX)
forward=''
# shellcheck disable=SC2317,SC2329 # Called by the EXIT trap.
cleanup() {
  [ -z "$forward" ] || kill "$forward" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
export INFISICAL_DISABLE_TELEMETRY=1
tty=
if [ -t 0 ] && [ -t 1 ]; then tty=1; fi

# The summary: one block per repository, then the next actions.
summary=() next=()
note() { summary+=("$*"); }
next_action() { in_list "$*" "${next[@]}" || next+=("$*"); }
finish() { # STATUS
  printf '\n==> Summary%s\n' "${dry_run:+ (dry run: nothing was changed)}"
  printf '%s\n' "${summary[@]}"
  if [ "${#next[@]}" -gt 0 ]; then
    printf '\nNext:\n'
    printf '  - %s\n' "${next[@]}"
  fi
  exit "$1"
}

# --- The GitHub tokens, and the forge's admin login -----------------------------------------------

step "GitHub tokens (asked only when the store does not have them)"
if [ -z "$dry_run" ]; then
  bash "$scripts/forge-accounts.sh" "$instance" "$factory_clone" --github-only \
    || fail "the GitHub tokens could not be stored: nothing was migrated"
fi
domain=$(yq '.infisical.hostAPI // ""' "$stores")
[[ $domain =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || fail "infisical.hostAPI of $stores is not an https URL"
slug=$(yq '.stores.platform.infisical.projectSlug // ""' "$stores")
environment=$(yq '.stores.platform.infisical.environmentSlug // ""' "$stores")
if [[ ! $slug =~ ^[a-z0-9-]+$ ]] || [[ ! $environment =~ ^[a-z0-9-]+$ ]]; then
  fail "no Infisical project slug for the platform in $stores"
fi
if ! infisical login status --domain "$domain" >/dev/null 2>&1; then
  [ -n "$tty" ] || fail "the Infisical login is asked in the terminal: run in a terminal"
  echo "Log in to Infisical ($domain) with your own account."
  infisical login --domain "$domain" || fail "the Infisical login failed"
fi
token=$(infisical user get token --plain --domain "$domain") || fail "cannot read the Infisical session"
printf 'Authorization: Bearer %s\n' "$token" >"$work/auth-header"
unset token
curl -sSf --retry 3 -H "@$work/auth-header" -o "$work/project.json" "$domain/api/v1/projects/slug/$slug" \
  || fail "cannot find the Infisical project $slug: does it exist, and is your account a member?"
rm -f "$work/auth-header"
project_id=$(yq -p json -oy '.id // ""' "$work/project.json")
[[ $project_id =~ ^[A-Za-z0-9-]+$ ]] || fail "no project ID for the slug $slug"
infisical export --domain "$domain" --projectId "$project_id" --env "$environment" --path / \
  --silent --expand=false --include-imports=false --format json >"$work/platform.json" \
  || fail "cannot read the Infisical project $slug"
secret() { # KEY FILE: the value into FILE; fails when missing
  NAME=$1 yq -p json -oy -r '[.[] | select(.key == strenv(NAME))] | .[0].value // ""' "$work/platform.json" \
    | tr -d '\n' >"$2"
  [ -s "$2" ]
}
missing=()
for key in FORGEJO_ADMIN_USERNAME FORGEJO_ADMIN_PASSWORD FORGE_MIRROR_GITHUB_TOKEN FORGE_GITHUB_READ_TOKEN; do
  secret "$key" "$work/$key" || missing+=("$key")
done
rm -f "$work/platform.json"
if [ "${#missing[@]}" -gt 0 ]; then
  note "Nothing migrated: the store has no ${missing[*]}."
  case " ${missing[*]} " in
    *' FORGEJO_ADMIN_'*) next_action "run technocomplex forge init (the forge's secrets), then technocomplex forge migrate again" ;;
    *) next_action "create the GitHub tokens as described above, then run technocomplex forge migrate again (it asks for them)" ;;
  esac
  finish 1
fi

# --- The forge ---------------------------------------------------------------------------------

step "The forge"
k --namespace forgejo get cronjob forge-config -o name >/dev/null 2>&1 \
  || { note "Nothing migrated: the accounts are not turned on (no CronJob forge-config in the namespace forgejo)."
       next_action "turn on forge-config (step 8, docs/forge.md, Turn the accounts on), then run technocomplex forge migrate again"
       finish 1; }
k --namespace forgejo port-forward --address 127.0.0.1 service/forgejo-http :3000 >"$work/forward.log" 2>&1 &
forward=$!
port=''
for _ in $(seq 60); do
  port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$work/forward.log" | head -n 1)
  [ -z "$port" ] || break
  kill -0 "$forward" 2>/dev/null || break
  sleep 0.5
done
[ -n "$port" ] || fail "kubectl port-forward to Forgejo failed: $(head -c 300 "$work/forward.log")"
echo "Forgejo's API through kubectl port-forward (127.0.0.1:$port); organization $org; mirrors on GitHub under $github_owner."

# forge-migrate.py, with the tokens in its environment only.
mover() { # COMMAND REPO [ARGS...]
  local command=$1 repo=$2 extra=()
  shift 2
  [ -z "$dry_run" ] || extra+=(--dry-run)
  [ "$rulesets_on_private" != true ] || extra+=(--rulesets-on-private)
  FORGEJO_ADMIN_USERNAME=$(cat "$work/FORGEJO_ADMIN_USERNAME") \
    FORGEJO_ADMIN_PASSWORD=$(cat "$work/FORGEJO_ADMIN_PASSWORD") \
    GITHUB_READ_TOKEN=$(cat "$work/FORGE_GITHUB_READ_TOKEN") \
    GITHUB_MIRROR_TOKEN=$(cat "$work/FORGE_MIRROR_GITHUB_TOKEN") \
    GITHUB_ADMIN_TOKEN=$(cat "$work/admin-token" 2>/dev/null || true) \
    python3 -I "$mover" --forge-url "http://127.0.0.1:$port" --org "$org" --github-owner "$github_owner" \
    ${FORGE_MIGRATE_GITHUB_API:+--github-api "$FORGE_MIGRATE_GITHUB_API"} \
    ${FORGE_MIGRATE_GITHUB_URL:+--github-url "$FORGE_MIGRATE_GITHUB_URL"} \
    ${FORGE_MIGRATE_FORGE_GIT_URL:+--forge-git-url "$FORGE_MIGRATE_FORGE_GIT_URL"} \
    --result "$work/result-$repo.json" "${extra[@]}" "$@" "$command" "$repo"
}
result() { # REPO KEY
  [ -f "$work/result-$1.json" ] || return 0
  KEY=$2 yq -p json -oy -r '.[strenv(KEY)] // ""' "$work/result-$1.json"
}

# The accounts' CronJob, now: the new repository gets its protections, then its teams.
run_forge_config() {
  local job
  job=forge-config-migrate-$(date +%s)
  k --namespace forgejo create job --from=cronjob/forge-config "$job" >/dev/null || return 1
  echo "  applying the protections (Job $job)"
  local deadline=$((SECONDS + ${FORGE_MIGRATE_CONFIG_TIMEOUT:-600})) state
  while :; do
    state=$(k --namespace forgejo get job "$job" -o jsonpath='{.status.succeeded}/{.status.failed}' 2>/dev/null || echo '/')
    case $state in
      [1-9]*/*) return 0 ;;
      */[1-9]*) echo "  the Job $job failed: kubectl -n forgejo logs job/$job" >&2; return 1 ;;
    esac
    [ "$SECONDS" -lt "$deadline" ] || { echo "  the Job $job did not finish in time" >&2; return 1; }
    sleep "$poll"
  done
}

# --- The GitHub rulesets, asked first -------------------------------------------------------------

# A public mirror's rulesets are replaced before its push mirror exists (the rulesets of before the
# forge require checks that only the forge runs, and would refuse the mirror's pushes): the token
# that writes them is asked now, for this run only, never stored.
rulesets=()
for repo in "${repos[@]}"; do
  status=0
  if [ -n "$resync" ]; then mover check-ruleset "$repo" --resync >/dev/null || status=$?
  else mover check-ruleset "$repo" >/dev/null || status=$?; fi
  [ "$status" != 3 ] || rulesets+=("$repo")
done
if [ "${#rulesets[@]}" -gt 0 ] && [ -z "$dry_run" ]; then
  step "GitHub rulesets of ${rulesets[*]}: only the mirror identity pushes"
  if [ -n "$tty" ]; then
    printf '%s\n' "A GitHub token with the administration of ${rulesets[*]} replaces their rulesets before their" \
      "push mirror exists. It is used for this run only, never stored. Create it at" \
      "https://github.com/settings/personal-access-tokens/new" \
      "  Token name:         forge rulesets" \
      "  Resource owner:     $github_owner" \
      "  Expiration:         1 day (delete it after this run)" \
      "  Repository access:  Only select repositories: ${rulesets[*]}" \
      "  Permissions:        Repository permissions: Administration: Read and write; nothing else" >&2
    printf 'GitHub admin token (Enter: those repositories fail after their import): ' >&2
  fi
  answer=''
  IFS= read -r -s answer || true
  [ -z "$tty" ] || echo >&2
  if [ -n "$answer" ]; then
    [[ $answer =~ ^(github_pat_[A-Za-z0-9_]{20,255}|ghp_[A-Za-z0-9]{36})$ ]] || fail "not a GitHub token: nothing was migrated"
    printf '%s' "$answer" >"$work/admin-token"
  fi
  unset answer
fi

# --- Each repository, in order --------------------------------------------------------------------

moved=() failed=() count=0 stopped=''
for repo in "${repos[@]}"; do
  count=$((count + 1))
  step "$repo ($count/${#repos[@]})"
  status=0
  if [ -n "$resync" ]; then mover migrate "$repo" --resync || status=$?; else mover migrate "$repo" || status=$?; fi
  if [ "$status" = 4 ]; then
    mover check "$repo" >/dev/null 2>&1 || true
    note "$repo: already on the forge, not touched (--resync to sync it again)"
    note "    mirror:      $(result "$repo" mirror_state)"
    note "    protections: $(result "$repo" protections)"
    note "    CI:          $(result "$repo" ci)"
    if [[ $(result "$repo" mirror_state) == *'branch filter'* ]]; then
      next_action "mirror every branch and tag of $repo, not only its branch filter: technocomplex forge migrate $repo --resync"
    fi
    continue
  fi
  if [ "$status" != 0 ]; then
    # Its own import, GitHub rulesets or push mirror: the next repositories do not depend on it.
    note "$repo: FAILED: $(result "$repo" error)"
    next_action "fix the error of $repo above, then run technocomplex forge migrate $repo --resync"
    failed+=("$repo")
    continue
  fi
  if [ -z "$dry_run" ]; then
    # The repository is on the forge and mirrored: the CronJob protects it at its next successful
    # run, so the advice is to fix the CronJob, not to import it again.
    if ! run_forge_config; then
      note "$repo: $(result "$repo" import); mirror: $(result "$repo" mirror)"
      note "    protections: FAILED: the accounts' Job did not succeed"
      next_action "see why the forge-config Job failed (kubectl -n forgejo logs job/<its name>); once a run succeeds (every five minutes), run technocomplex forge migrate again for the next repositories"
      failed+=("$repo") stopped=$repo
      break
    fi
    if ! mover check "$repo"; then
      note "$repo: $(result "$repo" import); mirror: $(result "$repo" mirror)"
      note "    protections: $(result "$repo" protections)"
      next_action "see the logs of the forge-config CronJob (kubectl -n forgejo logs), which protects every repository of the organization; once it has, run technocomplex forge migrate again for the next repositories"
      failed+=("$repo") stopped=$repo
      break
    fi
  fi
  moved+=("$repo")
done

# --- Summary ---------------------------------------------------------------------------------------

for repo in "${moved[@]}"; do
  note "$repo: $(result "$repo" import)"
  note "    mirror:      $(result "$repo" mirror)"
  [ -n "$dry_run" ] || note "    protections: $(result "$repo" protections)"
  note "    ruleset:     $(result "$repo" ruleset)"
  if [ -z "$dry_run" ]; then
    ci=$(result "$repo" ci)
    note "    CI:          $ci"
    case $ci in
      'on the forge'*)
        next_action "add each repository whose CI is green on the forge to requiredChecks.repositories (values/forge-config/values.yaml of the instance repository)" ;;
      'not moved'*) next_action "move the CI of $repo to .forgejo/workflows/ (its CI pull request, merged on the forge now); until then Forgejo runs its .github/workflows/, written for GitHub" ;;
    esac
  fi
done
if [ -n "$stopped" ]; then
  left=()
  seen=''
  for repo in "${repos[@]}"; do
    [ -z "$seen" ] || left+=("$repo")
    [ "$repo" != "$stopped" ] || seen=1
  done
  [ "${#left[@]}" -eq 0 ] || note "Not started: ${left[*]}"
fi
if [ "${#moved[@]}" -gt 0 ] && [ -z "$dry_run" ]; then
  next_action "point the agents at the forge (step 10): pushes to a private GitHub mirror are overwritten by the next mirror sync"
fi
if [ "${#failed[@]}" -gt 0 ]; then
  note "Failed: ${failed[*]}"
  finish 1
fi
finish 0
