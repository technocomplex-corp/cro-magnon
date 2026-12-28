#!/usr/bin/env bash
# Test technocomplex/scripts/forge-migrate.sh (`technocomplex forge migrate`) and
# scripts/forge/forge-migrate.py outside the toolbox, with a test instance repository, against
# stubs: the Infisical CLI and API (every token already in the store), kubectl (port-forward to
# the fake APIs, the accounts' CronJob), and fake-forge-github.py, a fake Forgejo API and a fake
# GitHub API whose Git repositories are local bare repositories. Checks the order, the import, the
# push mirrors (every branch and tag, public or private, with no branch filter), the protections,
# the rulesets, that a repository already moved is not touched, --resync, the refusals, Forgejo 15's
# failed import of an issue list that is a multiple of 45, that a failed repository does not stop
# the next ones but a failure of the protections does, and that no token is printed. Needs bash,
# git, yq and python3.
set -euo pipefail
repo_root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
server=''
cleanup() {
  [ -z "$server" ] || kill "$server" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

read_token=github_pat_11READREAD0123456789_readonlyreadonlyreadonlyreadonly012345
mirror_token=github_pat_11ABCDEFG0123456789_abcdefghijklmnopqrstuvwxyz0123456789
admin_token=github_pat_11ADMINADM0123456789_adminadminadminadminadminadminadmin01
state=$work/state
mkdir -p "$state/forge/example" "$state/github/acme" "$work/bin" "$work/home"

# --- GitHub's repositories: two private projects and a public factory ----------------------------

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
seed() { # NAME PRIVATE
  local src=$work/src/$1
  git init --quiet -b main "$src"
  mkdir -p "$src/.github/workflows"
  echo "name: checks" >"$src/.github/workflows/checks.yaml"
  git -C "$src" add -A
  git -C "$src" commit --quiet -m "feat: $1"
  git -C "$src" tag v0.1.0
  git -C "$src" switch --quiet -c feat/1-thing
  git -C "$src" commit --quiet --allow-empty -m "feat: a branch"
  git -C "$src" switch --quiet main
  git clone --quiet --bare "$src" "$state/github/acme/$1.git"
  [ "$2" = private ] && touch "$state/github/$1.private"
  return 0
}
seed alpha private
seed beta private
seed factory public
# An old ruleset of the agents on the public repository: replaced by the mirror's.
echo '[{"id": 7, "name": "main: required checks", "target": "branch", "enforcement": "active", "rules": [{"type": "required_status_checks"}]}]' \
  >"$state/rulesets-factory.json"

# --- The instance ----------------------------------------------------------------------------------

instance=$work/instance
mkdir -p "$instance/values/forge-config" "$instance/values/secret-stores"
cat >"$instance/values/secret-stores/values.yaml" <<'EOF'
infisical:
  hostAPI: https://infisical.example.com
stores:
  platform:
    infisical: {projectSlug: platform-test, environmentSlug: prod}
EOF
printf 'organization:\n  name: example\n' >"$instance/values/forge-config/values.yaml"
cat >"$instance/values/forge-config/tokens.yaml" <<'EOF'
projects:
  agents-dev: {projectSlug: agents-dev-test, environmentSlug: prod}
  agents-ops: {projectSlug: agents-ops-test, environmentSlug: prod}
EOF
cat >"$instance/values/forge-config/mirrors.yaml" <<'EOF'
github:
  owner: acme
repositories: [beta, alpha, factory]
EOF

# --- Stubs ------------------------------------------------------------------------------------------

store=$work/store
mkdir -p "$store/id-platform" "$store/id-dev" "$store/id-ops"
printf forge-admin >"$store/id-platform/FORGEJO_ADMIN_USERNAME"
printf 'Admin-Password-0123456789' >"$store/id-platform/FORGEJO_ADMIN_PASSWORD"
printf '%s' "$mirror_token" >"$store/id-platform/FORGE_MIRROR_GITHUB_TOKEN"
printf '%s' "$read_token" >"$store/id-platform/FORGE_GITHUB_READ_TOKEN"
printf 'github_pat_renovate0123456789abcdefghij' >"$store/id-platform/RENOVATE_GITHUB_COM_TOKEN"
touch "$work/kubeconfig"
cat >"$work/bin/infisical" <<EOF
#!/usr/bin/env bash
set -euo pipefail
project() { while [ "\$#" -gt 0 ]; do [ "\$1" != --projectId ] || { echo "\$2"; return; }; shift; done; }
case "\$1 \${2:-}" in
  'login status') exit 0 ;;
  'user get') echo fake.session.token ;;
  'export '*)
    dir=$store/\$(project "\$@")
    json=\$(mktemp)
    yq -n -oj '[]' >"\$json"
    for f in "\$dir"/*; do
      [ -e "\$f" ] || continue
      NAME=\$(basename "\$f") VALUE=\$(cat "\$f") yq -i -oj '. += [{"key": strenv(NAME), "value": strenv(VALUE)}]' "\$json"
    done
    cat "\$json"
    rm -f "\$json" ;;
  *) echo "unexpected: \$*" >&2; exit 1 ;;
esac
EOF
cat >"$work/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
for arg in "$@"; do url=$arg; done
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do [ "${args[i]}" != -o ] || out=${args[i + 1]}; done
case $url in
  */slug/platform-test) echo '{"id": "id-platform"}' >"$out" ;;
  */slug/agents-dev-test) echo '{"id": "id-dev"}' >"$out" ;;
  */slug/agents-ops-test) echo '{"id": "id-ops"}' >"$out" ;;
  *) echo "unexpected URL: $url" >&2; exit 22 ;;
esac
EOF
# The fake APIs run for the whole test; port-forward prints their port.
python3 "$repo_root/test/technocomplex/fake-forge-github.py" "$state" >"$work/server.log" 2>&1 &
server=$!
# Up to 30 s, as the scripts wait for a port-forward: the tests run in parallel on a small runner.
for _ in $(seq 300); do
  grep -q Forwarding "$work/server.log" && break
  kill -0 "$server" 2>/dev/null || break
  sleep 0.1
done
port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$work/server.log")
[ -n "$port" ] || fail "the fake APIs did not start: $(cat "$work/server.log")"
cat >"$work/bin/kubectl" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$work/kubectl.log"
case " \$* " in
  *' port-forward '*) echo "Forwarding from 127.0.0.1:$port -> 3000"; exec sleep 600 ;;
  *' get cronjob forge-config -o name '*) [ ! -e "$work/no-accounts" ] || { echo "NotFound" >&2; exit 1; }; echo cronjob.batch/forge-config ;;
  *' create job --from=cronjob/forge-config '*)
    # The accounts' CronJob protects every repository of the organization.
    for r in "$state"/forge/example/*.git; do [ -e "\$r" ] && touch "$state/protected-\$(basename "\$r" .git)"; done ;;
  *' get job '*) if [ -e "$work/job-fails" ]; then echo '/1'; else echo '1/'; fi ;;
  *) echo "unexpected kubectl: \$*" >&2; exit 1 ;;
esac
EOF
chmod +x "$work/bin/infisical" "$work/bin/curl" "$work/bin/kubectl"

script=$repo_root/technocomplex/scripts/forge-migrate.sh
run() { # the script as technocomplex runs it, without a terminal
  HOME=$work/home FORGE_ACCOUNTS_TEST=1 KUBECONFIG=$work/kubeconfig TECHNOCOMPLEX_CONTEXT='' TECHNOCOMPLEX_POLL=0 \
    FORGE_MIGRATE_GITHUB_API="http://127.0.0.1:$port/gh" FORGE_MIGRATE_GITHUB_URL="file://$state/github" \
    FORGE_MIGRATE_FORGE_GIT_URL="file://$state/forge" PATH="$work/bin:$PATH" \
    "$script" "$instance" "$repo_root" "$@"
}
no_token_printed() { # FILE
  local t
  for t in "$read_token" "$mirror_token" "$admin_token" Admin-Password-0123456789; do
    if grep -qF -- "$t" "$1"; then fail "a token was printed in $1"; fi
  done
}
refs() { git --git-dir="$1" for-each-ref --format='%(refname) %(objectname)' refs/heads refs/tags; }

# 1. Refusals before anything: an unknown repository, no argument, both.
if run nope </dev/null >"$work/out" 2>&1; then fail "an unknown repository was accepted"; fi
grep -q 'nope is not in values/forge-config/mirrors.yaml' "$work/out" || fail "unknown: $(cat "$work/out")"
if run </dev/null >/dev/null 2>&1; then fail "ran without repositories"; fi
if run --all alpha </dev/null >/dev/null 2>&1; then fail "ran with --all and a repository"; fi

# 2. Dry run: says what it would do, changes nothing.
run --all --dry-run </dev/null >"$work/out-dry" 2>&1 || { cat "$work/out-dry"; fail "the dry run failed"; }
[ -z "$(ls "$state/forge/example")" ] || fail "the dry run imported something"
grep -q 'dry run: nothing was changed' "$work/out-dry" || fail "dry run: $(cat "$work/out-dry")"

# 3. No accounts yet: nothing migrated, the next action says so.
touch "$work/no-accounts"
if run --all </dev/null >"$work/out" 2>&1; then fail "ran without the accounts"; fi
grep -q 'turn on forge-config' "$work/out" || fail "no accounts: $(cat "$work/out")"
rm "$work/no-accounts"

# 4. --all without the admin token: the private ones move, in the file's order; the public one stops
# the run before its push mirror exists (its required-checks ruleset would refuse the mirror).
run --all </dev/null >"$work/out0" 2>&1 && fail "the public repository moved without its ruleset"
order=$(grep -o '^==> [a-z]* ([0-9]/3)' "$work/out0" | cut -d' ' -f2 | tr '\n' ' ')
[ "$order" = "beta alpha factory " ] || fail "wrong order: $order"
grep -q 'factory: FAILED: the GitHub rulesets of this repository must be replaced' "$work/out0" || fail "no ruleset: $(cat "$work/out0")"
[ ! -s "$state/mirrors-factory.json" ] || [ "$(yq -p json -oy 'length' "$state/mirrors-factory.json")" = 0 ] \
  || fail "a mirror was set up before the ruleset"
# Again with the admin token (standard input, as at the prompt): the ruleset first, then the mirror.
printf '%s\n' "$admin_token" | run --all --resync >"$work/out1" 2>&1 || { cat "$work/out1"; fail "the run with the admin token failed"; }
[ "$(yq -p json -oy '[.[].name] | sort | join(",")' "$state/rulesets-factory.json")" = \
  "Mirror: only the mirror identity pushes branches,Mirror: only the mirror identity pushes tags" ] \
  || fail "rulesets: $(cat "$state/rulesets-factory.json")"
[ "$(yq -p json -oy '.[0].bypass_actors[0].actor_type' "$state/rulesets-factory.json")" = OrganizationAdmin ] || fail "bypass"
grep -q "deleting the ruleset \"main: required checks\"" "$work/out1" || fail "the old ruleset was not removed: $(cat "$work/out1")"
for r in alpha beta factory; do
  [ -d "$state/forge/example/$r.git" ] || fail "$r was not imported"
  [ "$(yq -p json -oy '.issues and .pull_requests and .labels and .milestones and .private and (.mirror | not)' "$state/migrate-$r.json")" = true ] \
    || fail "$r: the import did not ask for everything: $(cat "$state/migrate-$r.json")"
  [ -e "$state/protected-$r" ] || fail "$r: protections not applied"
done
# Every branch and tag, private or public: no branch filter.
for r in alpha factory; do
  [ "$(yq -p json -oy '.[0].branch_filter' "$state/mirrors-$r.json")" = "" ] || fail "$r: mirror with a branch filter"
done
[ "$(yq -p json -oy '.[0].sync_on_commit' "$state/mirrors-alpha.json")" = true ] || fail "mirror not synced on push"
[ "$(refs "$state/forge/example/alpha.git")" = "$(refs "$state/github/acme/alpha.git")" ] || fail "alpha: GitHub differs"
grep -q 'alpha: imported' "$work/out1" || fail "no summary line for alpha"
grep -q 'push mirror of every branch and tag, synced' "$work/out1" || fail "summary: private mirror"
[ "$(refs "$state/forge/example/factory.git")" = "$(refs "$state/github/acme/factory.git")" ] || fail "factory: GitHub differs"
git --git-dir="$state/github/acme/factory.git" rev-parse --verify -q refs/heads/feat/1-thing >/dev/null \
  || fail "the public mirror lacks a branch"
grep -q 'none: the GitHub plan has no rulesets on private repositories' "$work/out1" || fail "summary: private ruleset"
grep -q "move the CI of alpha to .forgejo/workflows/" "$work/out1" || fail "next: CI"
no_token_printed "$work/out1"

# 5. Again: each repository is already on the forge and is not touched.
# A push mirror with the branch filter of an earlier version: the next action is to resync it.
yq -i -p json -oj '.[0].branch_filter = "main"' "$state/mirrors-alpha.json"
cp "$state/calls.log" "$work/calls-before"
run alpha </dev/null >"$work/out2" 2>&1 || { cat "$work/out2"; fail "the second run failed"; }
grep -q 'alpha: already on the forge, not touched' "$work/out2" || fail "second run: $(cat "$work/out2")"
grep -q 'branch filter main' "$work/out2" || fail "the branch filter is not reported: $(cat "$work/out2")"
grep -q 'technocomplex forge migrate alpha --resync' "$work/out2" || fail "no next action for the branch filter"
if diff "$work/calls-before" "$state/calls.log" | grep -E '^> (POST|PUT|DELETE)'; then fail "the second run changed something"; fi

# 6. The ruleset in place: nothing more to write.
FORGEJO_ADMIN_USERNAME=forge-admin FORGEJO_ADMIN_PASSWORD=Admin-Password-0123456789 GITHUB_READ_TOKEN=$read_token \
  python3 "$repo_root/scripts/forge/forge-migrate.py" --forge-url "http://127.0.0.1:$port" \
  --org example --github-owner acme --github-api "http://127.0.0.1:$port/gh" --resync check-ruleset factory >"$work/out4" 2>&1 \
  || { cat "$work/out4"; fail "the ruleset is not seen in place"; }

# 7. --resync with nothing of its own on the forge: imported again.
old=$(yq -p json -oy '.created_at' "$state/forge-meta-beta.json")
sleep 1
run beta --resync </dev/null >"$work/out5" 2>&1 || { cat "$work/out5"; fail "resync failed"; }
grep -q 'deleting it to import it again' "$work/out5" || fail "resync did not import again: $(cat "$work/out5")"
[ "$(yq -p json -oy '.created_at' "$state/forge-meta-beta.json")" != "$old" ] || fail "beta was not imported again"
[ "$(yq -p json -oy 'length' "$state/mirrors-beta.json")" = 1 ] || fail "resync left two mirrors"

# 8. --resync with work of its own on the forge: kept, the mirror set again.
git --git-dir="$state/forge/example/beta.git" update-ref refs/heads/feat/2-forge-only \
  "$(git --git-dir="$state/forge/example/beta.git" commit-tree -m 'feat: on the forge' \
    "$(git --git-dir="$state/forge/example/beta.git" rev-parse 'main^{tree}')" -p main)"
old=$(yq -p json -oy '.created_at' "$state/forge-meta-beta.json")
run beta --resync </dev/null >"$work/out6" 2>&1 || { cat "$work/out6"; fail "resync with own work failed"; }
grep -q 'kept: the forge copy has work of its own (refs/heads/feat/2-forge-only' "$work/out6" || fail "own work: $(cat "$work/out6")"
[ "$(yq -p json -oy '.created_at' "$state/forge-meta-beta.json")" = "$old" ] || fail "beta was imported again despite its own work"
git --git-dir="$state/github/acme/beta.git" rev-parse --verify -q refs/heads/feat/2-forge-only >/dev/null || fail "the mirror did not push it"

# 9. GitHub has work the forge lacks: the push mirror is refused (it would erase it); the next
# repository, which does not depend on it, still moves.
git --git-dir="$state/github/acme/alpha.git" update-ref refs/heads/fix/3-on-github \
  "$(git --git-dir="$state/github/acme/alpha.git" commit-tree -m 'fix: on GitHub' \
    "$(git --git-dir="$state/github/acme/alpha.git" rev-parse 'main^{tree}')" -p main)"
touch "$state/activity-alpha"
if run alpha factory --resync </dev/null >"$work/out7" 2>&1; then fail "the mirror erased GitHub's work"; fi
grep -q 'GitHub has work the forge does not (refs/heads/fix/3-on-github)' "$work/out7" || fail "refusal: $(cat "$work/out7")"
grep -q 'Failed: alpha' "$work/out7" || fail "alpha is not reported as failed: $(cat "$work/out7")"
if grep -q 'Not started' "$work/out7"; then fail "the run stopped at alpha: $(cat "$work/out7")"; fi
grep -q '^factory: imported' "$work/out7" || fail "factory did not move after alpha failed: $(cat "$work/out7")"
git --git-dir="$state/github/acme/alpha.git" rev-parse --verify -q refs/heads/fix/3-on-github >/dev/null || fail "GitHub's branch was erased"
no_token_printed "$work/out7"

# 10. A public repository imported on the forge whose run failed before its mirror, its mirror
# rulesets written by hand since: --resync, without the admin token, imports
# it again and mirrors every branch and tag.
seed gamma public
printf 'github:\n  owner: acme\nrepositories: [gamma]\n' >"$instance/values/forge-config/mirrors.yaml"
echo '[{"id": 7, "name": "main: required checks", "target": "branch", "enforcement": "active", "rules": [{"type": "required_status_checks"}]}]' \
  >"$state/rulesets-gamma.json"
if run gamma </dev/null >"$work/out8" 2>&1; then fail "gamma moved without its ruleset"; fi
[ -d "$state/forge/example/gamma.git" ] || fail "gamma was not imported"
[ ! -s "$state/mirrors-gamma.json" ] || [ "$(yq -p json -oy 'length' "$state/mirrors-gamma.json")" = 0 ] \
  || fail "gamma: a mirror before its ruleset"
# The mirror's rulesets, written by hand (GitHub answers no actor_id for OrganizationAdmin).
cat >"$state/rulesets-gamma.json" <<'EOF'
[{"id": 21, "name": "Mirror: only the mirror identity pushes branches", "target": "branch", "enforcement": "active",
  "conditions": {"ref_name": {"include": ["~ALL"], "exclude": []}},
  "rules": [{"type": "creation"}, {"type": "update"}, {"type": "deletion"}, {"type": "non_fast_forward"}],
  "bypass_actors": [{"actor_type": "OrganizationAdmin", "actor_id": null, "bypass_mode": "always"}]},
 {"id": 22, "name": "Mirror: only the mirror identity pushes tags", "target": "tag", "enforcement": "active",
  "conditions": {"ref_name": {"include": ["~ALL"], "exclude": []}},
  "rules": [{"type": "creation"}, {"type": "update"}, {"type": "deletion"}, {"type": "non_fast_forward"}],
  "bypass_actors": [{"actor_type": "OrganizationAdmin", "actor_id": null, "bypass_mode": "always"}]}]
EOF
cp "$state/calls.log" "$work/calls-before"
run gamma --resync </dev/null >"$work/out9" 2>&1 || { cat "$work/out9"; fail "the resync of gamma failed"; }
grep -q 'deleting it to import it again' "$work/out9" || fail "gamma was not imported again: $(cat "$work/out9")"
grep -q 'in place: only the mirror identity pushes' "$work/out9" || fail "gamma: rulesets not seen in place: $(cat "$work/out9")"
if diff "$work/calls-before" "$state/calls.log" | grep -E '^> (POST|PUT|DELETE) /gh/'; then fail "gamma: a ruleset was written"; fi
[ "$(yq -p json -oy '.[0].branch_filter' "$state/mirrors-gamma.json")" = "" ] || fail "gamma: mirror with a branch filter"
[ "$(refs "$state/forge/example/gamma.git")" = "$(refs "$state/github/acme/gamma.git")" ] || fail "gamma: GitHub differs"
grep -q 'push mirror of every branch and tag, synced' "$work/out9" || fail "gamma summary: $(cat "$work/out9")"
no_token_printed "$work/out9"

# 11. Forgejo 15's GitHub migration reads GitHub's issue list (issues and pull requests) 45 at a
# time: with a multiple of 45, it reads the first page again and fails on a duplicate issue number
# (the fake has the bug). The command refuses before it deletes or imports anything, and goes on
# with the next repository.
seed delta private
seed epsilon private
printf 'github:\n  owner: acme\nrepositories: [delta, epsilon]\n' >"$instance/values/forge-config/mirrors.yaml"
echo 90 >"$state/github/delta.issues"
# The failure as the owner saw it, by Forgejo's import itself.
code=$(python3 -I - "http://127.0.0.1:$port/api/v1/repos/migrate" "file://$state/github/acme/delta.git" "$read_token" <<'PY'
import base64, json, sys, urllib.error, urllib.request
url, clone, token = sys.argv[1:]
body = json.dumps({"clone_addr": clone, "service": "github", "auth_token": token, "repo_owner": "example",
                   "repo_name": "delta", "issues": True}).encode()
request = urllib.request.Request(url, data=body, method="POST", headers={
    "Authorization": "Basic " + base64.b64encode(b"forge-admin:Admin-Password-0123456789").decode(),
    "Content-Type": "application/json"})
try:
    urllib.request.urlopen(request)
    print("no error")
except urllib.error.HTTPError as e:
    print(e.code, e.read().decode())
PY
)
[[ $code == '500 '*'UNIQUE constraint failed: issue.repo_id, issue.index'* ]] || fail "the fake has not Forgejo's bug: $code"
[ ! -e "$state/forge/example/delta.git" ] || fail "the failed import was left on the forge"
# The first import: refused before it starts; epsilon moves all the same.
if run delta epsilon </dev/null >"$work/out10" 2>&1; then fail "delta was imported with 90 issues and pull requests"; fi
grep -q 'delta: FAILED: GitHub lists 90 issues and pull requests on acme/delta, a multiple of 45' "$work/out10" \
  || fail "delta: $(cat "$work/out10")"
grep -q 'Open one more issue on GitHub' "$work/out10" || fail "delta: no way out: $(cat "$work/out10")"
[ ! -e "$state/migrate-delta.json" ] || fail "delta: the import was asked"
grep -q '^epsilon: imported' "$work/out10" || fail "epsilon did not move after delta failed: $(cat "$work/out10")"
grep -q 'Failed: delta' "$work/out10" || fail "the summary does not name delta: $(cat "$work/out10")"
grep -q 'technocomplex forge migrate delta --resync' "$work/out10" || fail "no next action for delta"
grep -q 'point the agents at the forge' "$work/out10" || fail "no step 10 for epsilon, which moved"
# One more issue on GitHub: imported. Then 90 again, and --resync: the forge copy is kept as it is.
echo 91 >"$state/github/delta.issues"
run delta </dev/null >"$work/out11" 2>&1 || { cat "$work/out11"; fail "delta with 91 issues and pull requests"; }
echo 90 >"$state/github/delta.issues"
old=$(yq -p json -oy '.created_at' "$state/forge-meta-delta.json")
cp "$state/calls.log" "$work/calls-before"
if run delta --resync </dev/null >"$work/out12" 2>&1; then fail "delta was imported again with 90 issues and pull requests"; fi
grep -q 'a multiple of 45' "$work/out12" || fail "delta resync: $(cat "$work/out12")"
if diff "$work/calls-before" "$state/calls.log" | grep -E '^> (POST|PUT|DELETE) /api/v1/repos/'; then
  fail "the forge copy of delta was changed"
fi
[ "$(yq -p json -oy '.created_at' "$state/forge-meta-delta.json")" = "$old" ] || fail "delta was deleted"
# Forgejo 16 has the fix: no refusal.
echo '16.0.0+gitea-1.22.0' >"$state/forge-version"
sleep 1
run delta --resync </dev/null >"$work/out13" 2>&1 || { cat "$work/out13"; fail "delta on Forgejo 16"; }
grep -q 'deleting it to import it again' "$work/out13" || fail "delta was not imported again: $(cat "$work/out13")"
rm "$state/forge-version"
echo 91 >"$state/github/delta.issues"

# A repository without issues on GitHub: its issue list is not read (GitHub answers 410).
touch "$state/github/epsilon.no-issues"
run epsilon --resync </dev/null >"$work/out15" 2>&1 || { cat "$work/out15"; fail "epsilon without issues"; }
rm "$state/github/epsilon.no-issues"

# 12. A failure of the protections, which the accounts' CronJob applies to every repository, stops
# the run: the next repositories are not started.
touch "$work/job-fails"
if run delta epsilon --resync </dev/null >"$work/out14" 2>&1; then fail "the run succeeded without protections"; fi
rm "$work/job-fails"
grep -q 'protections: FAILED' "$work/out14" || fail "protections: $(cat "$work/out14")"
grep -q 'Not started: epsilon' "$work/out14" || fail "the run went on after the protections failed: $(cat "$work/out14")"
for out in out10 out11 out12 out13 out14; do no_token_printed "$work/$out"; done
echo "forge-migrate: all tests passed"
