#!/usr/bin/env bash
# Test technocomplex/scripts/forge-init.sh (`technocomplex forge init`) and status.sh
# (`technocomplex status`) outside the toolbox, against a fake cluster: a kubectl stub that answers
# from JSON files (Applications, Jobs, the runner). forge-secrets.sh and forge-accounts.sh are
# replaced by stubs that record their calls (they have their own tests). Checks the order of the
# steps, that each one is skipped when not needed, the summary and its next action, and the lines
# of status.
# Needs bash and yq.
set -euo pipefail
repo_root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# A fake ai-factory clone: the real forge-init.sh and status.sh, stubbed forge-secrets and
# forge-accounts.
clone=$work/ai-factory
mkdir -p "$clone/technocomplex/scripts" "$work/bin" "$work/instance"
cp "$repo_root/technocomplex/scripts/forge-init.sh" "$repo_root/technocomplex/scripts/status.sh" \
  "$clone/technocomplex/scripts/"
for name in forge-secrets forge-accounts; do
  cat >"$clone/technocomplex/scripts/$name.sh" <<EOF
#!/usr/bin/env bash
echo "$name \$*" >>"$work/calls"
# fail-NAME: every call fails; when it holds "full", only the calls without --runner-only.
if [ -e "$work/fail-$name" ] && { [ ! -s "$work/fail-$name" ] || [[ " \$* " != *' --runner-only '* ]]; }; then
  echo "error: $name failed" >&2
  exit 1
fi
echo "$name: nothing to write"
EOF
  chmod +x "$clone/technocomplex/scripts/$name.sh"
done

# The fake cluster.
cluster=$work/cluster
mkdir -p "$cluster"
app() { # NAME SYNC HEALTH
  printf '{"metadata": {"name": "%s"}, "status": {"sync": {"status": "%s"}, "health": {"status": "%s"}}}' "$1" "$2" "$3"
}
set_apps() { # "NAME SYNC HEALTH"...
  local entry sep='' out='{"items": ['
  for entry in "$@"; do
    # shellcheck disable=SC2086 # Split on purpose.
    out+="$sep$(app $entry)"
    sep=,
  done
  printf '%s]}\n' "$out" >"$cluster/apps.json"
}
set_es() { # READY (True, False) or missing
  if [ "$1" = missing ]; then rm -f "$cluster/es.json"; return; fi
  printf '{"status": {"conditions": [{"type": "Ready", "status": "%s"}]}}\n' "$1" >"$cluster/es.json"
}
echo '{"items": []}' >"$cluster/jobs.json"
printf 'forgejo\nforgejo-runner\nbuildkit\n' >"$cluster/namespaces"

cat >"$work/bin/kubectl" <<EOF
#!/usr/bin/env bash
set -euo pipefail
cluster=$cluster
args=() ns=''
while [ "\$#" -gt 0 ]; do
  case \$1 in
    --context | --request-timeout) shift 2 ;;
    --namespace) ns=\$2; shift 2 ;;
    *) args+=("\$1"); shift ;;
  esac
done
set -- "\${args[@]}"
echo "\${ns:+-n \$ns }\$*" >>"$work/kubectl.log"
case "\$*" in
  'get --raw /readyz') echo ok ;;
  'config current-context') echo test ;;
  'get applications.argoproj.io -o json') cat "\$cluster/apps.json" ;;
  'get applications.argoproj.io '*' --ignore-not-found -o json')
    NAME=\$3 yq -p json -oj '.items[] | select(.metadata.name == strenv(NAME))' "\$cluster/apps.json" ;;
  'get namespace '*) ! grep -qx "\$3" "\$cluster/namespaces" || echo "namespace/\$3" ;;
  'annotate externalsecrets.external-secrets.io --all '*) ;;
  'get externalsecrets.external-secrets.io forge-backup --ignore-not-found -o json') [ ! -e "\$cluster/es.json" ] || cat "\$cluster/es.json" ;;
  'get jobs -o json') cat "\$cluster/jobs.json" ;;
  'get job '*' -o json') NAME=\$3 yq -p json -oj '.items[] | select(.metadata.name == strenv(NAME))' "\$cluster/jobs.json" ;;
  'create job --from=cronjob/'*)
    cron=\${3#--from=cronjob/} name=\$4
    if [ -e "\$cluster/fail-\$cron" ]; then
      status='{"failed": 1, "conditions": [{"type": "Failed", "status": "True"}]}'
    else
      status='{"succeeded": 1, "completionTime": "2026-12-27T10:00:00Z"}'
    fi
    NAME=\$name STATUS=\$status yq -i -p json -oj '.items += [{"metadata": {"name": strenv(NAME)}, "status": (strenv(STATUS) | from_json)}]' "\$cluster/jobs.json"
    echo "job.batch/\$name created" ;;
  'logs job/'*) echo "restic: the repository could not be opened" ;;
  'get pods -o json') cat "\$cluster/runner-pods.json" 2>/dev/null || echo '{"items": []}' ;;
  'get jobs.batch -o json') cat "\$cluster/runner-jobs.json" 2>/dev/null || echo '{"items": []}' ;;
  *) echo "kubectl stub: unexpected: \$*" >&2; exit 1 ;;
esac
EOF
chmod +x "$work/bin/kubectl"

out=$work/out
init() { # forge-init.sh, as technocomplex runs it, without a terminal
  : >"$work/kubectl.log"
  TECHNOCOMPLEX_POLL=0 TECHNOCOMPLEX_CONTEXT=test PATH="$work/bin:$PATH" \
    "$clone/technocomplex/scripts/forge-init.sh" "$work/instance" "$clone" "$@" </dev/null >"$out" 2>&1
}
status() {
  TECHNOCOMPLEX_NOW=$(date -d 2026-12-27T12:00:00Z +%s) PATH="$work/bin:$PATH" \
    "$clone/technocomplex/scripts/status.sh" >"$out" 2>&1
}
expect() { grep -qF -- "$1" "$out" || { cat "$out" >&2; fail "missing in the output: $1"; }; }
created() { grep -c 'create job' "$work/kubectl.log" || true; }

echo "==> the forge not turned on: secrets written, then the next action"
set_apps "argocd Synced Healthy"
if init; then fail "forge init succeeded without the forge"; fi
expect "done     secrets"
expect "FAILED   the forge: not turned on (no Application forgejo forgejo-runner)"
expect "Next: turn the forge on in the instance repository"
grep -qx "forge-secrets $work/instance $clone --without-backup" "$work/calls" \
  || fail "forge-secrets not called with the instance, the clone and --without-backup: $(cat "$work/calls")"

echo "==> secrets that fail stop everything"
touch "$work/fail-forge-secrets"
if init; then fail "forge init went on after forge-secrets failed"; fi
expect "FAILED   secrets"
if grep -q 'get applications' "$work/kubectl.log"; then fail "the cluster was read after the secrets failed"; fi
rm "$work/fail-forge-secrets"

echo "==> the forge not ready within the timeout"
set_apps "forgejo Synced Progressing" "buildkit Synced Healthy" "forgejo-runner Synced Healthy"
if init --timeout 0; then fail "forge init succeeded with the forge not ready"; fi
expect "FAILED   the forge: not ready after 0s (forgejo (Synced Progressing))"
expect "Next: see why with kubectl -n argocd get applications"
grep -q 'force-sync=' "$work/kubectl.log" || fail "the ExternalSecrets were not refreshed"

echo "==> KEDA on, Forgejo not ready within the timeout: no runner token yet"
set_apps "keda Synced Healthy" "forgejo Synced Progressing" "buildkit Synced Healthy" "forgejo-runner Synced Healthy"
: >"$work/calls"
if init --timeout 0; then fail "forge init succeeded with the forge not ready"; fi
expect "FAILED   the forge: not ready after 0s (forgejo (Synced Progressing))"
grep -q 'force-sync=' "$work/kubectl.log" || fail "the ExternalSecrets were not refreshed before waiting for Forgejo"
! grep -q forge-accounts "$work/calls" || fail "the runner's tokens were issued before Forgejo was ready"

echo "==> the runner not ready within the timeout, after its tokens"
set_apps "keda Synced Healthy" "forgejo Synced Healthy" "buildkit Synced Healthy" "forgejo-runner Synced Degraded"
if init --timeout 0; then fail "forge init succeeded with the runner not ready"; fi
expect "FAILED   the forge: not ready after 0s (forgejo-runner (Synced Degraded))"
grep -qx "forge-accounts $work/instance $clone --runner-only" "$work/calls" \
  || fail "the runner's tokens were not issued before waiting for the runner: $(cat "$work/calls")"
[ "$(grep -c 'force-sync=' "$work/kubectl.log")" -ge 6 ] || fail "the ExternalSecrets were not refreshed again after the runner's tokens"

echo "==> the runner's tokens failing stops the run"
touch "$work/fail-forge-accounts"
if init; then fail "forge init went on after the runner's tokens failed"; fi
expect "FAILED   the forge: the runner's tokens"
rm "$work/fail-forge-accounts"

echo "==> the runner in its fallback mode, without KEDA: its tokens all the same (the registry's)"
mkdir -p "$work/instance/values/forgejo-runner"
printf 'mode: cronJob\n' >"$work/instance/values/forgejo-runner/values.yaml"
set_apps "forgejo Synced Healthy" "forgejo-runner Synced Healthy"
: >"$work/calls"
init || { cat "$out"; fail "forge init failed with the runner in cronJob mode"; }
grep -qx "forge-accounts $work/instance $clone --runner-only" "$work/calls" || fail "no runner token for the cronJob mode"
echo "==> the runner in keda mode without the keda Application: its token all the same"
printf 'mode: keda\n' >"$work/instance/values/forgejo-runner/values.yaml"
set_apps "forgejo Synced Healthy" "forgejo-runner Synced Healthy"
: >"$work/calls"
init || { cat "$out"; fail "forge init failed with the runner in keda mode"; }
grep -qx "forge-accounts $work/instance $clone --runner-only" "$work/calls" || fail "no runner token for mode keda"
rm -r "$work/instance/values/forgejo-runner"

echo "==> BuildKit is optional: the forge is ready without it"
set_apps "forgejo Synced Healthy" "forgejo-runner Synced Healthy"
init || { cat "$out"; fail "forge init failed without BuildKit"; }
expect "done     the forge: forgejo forgejo-runner Synced and Healthy"

echo "==> BuildKit turned on is waited for"
set_apps "forgejo Synced Healthy" "buildkit Synced Progressing" "forgejo-runner Synced Healthy"
if init --timeout 0; then fail "forge init succeeded with BuildKit not ready"; fi
expect "FAILED   the forge: not ready after 0s (buildkit (Synced Progressing))"

echo "==> the forge ready, no accounts yet: tokens skipped"
set_apps "forgejo Synced Healthy" "buildkit Synced Healthy" "forgejo-runner Synced Healthy"
: >"$work/calls"
init || { cat "$out"; fail "forge init failed"; }
expect "done     the forge: forgejo forgejo-runner buildkit Synced and Healthy"
expect "skipped  tokens: the accounts are not turned on yet"
expect "The forge is ready"
[ "$(grep forge-accounts "$work/calls")" = "forge-accounts $work/instance $clone --runner-only" ] \
  || fail "without the accounts, forge-accounts ran for more than the runner's tokens: $(cat "$work/calls")"
! grep -q 'create job\|forge-backup' "$work/kubectl.log" || fail "forge init touched the backup"

echo "==> the accounts on: their tokens"
set_apps "forgejo Synced Healthy" "buildkit Synced Healthy" "forgejo-runner Synced Healthy" "forge-config Synced Healthy"
init || { cat "$out"; fail "forge init failed with the accounts"; }
expect "done     tokens"
grep -qx "forge-accounts $work/instance $clone" "$work/calls" || fail "forge-accounts not called once the accounts are on"
echo full >"$work/fail-forge-accounts"
if init; then fail "forge init succeeded although forge-accounts failed"; fi
expect "FAILED   tokens"
rm "$work/fail-forge-accounts"

echo "==> status"
printf '{"items": [{"metadata": {"name": "forge-config-29001", "ownerReferences": [{"kind": "CronJob", "name": "forge-config"}]}, "status": {"succeeded": 1, "completionTime": "2026-12-27T11:55:00Z"}}]}\n' \
  >"$cluster/jobs.json"
echo '{"items": [{"status": {"phase": "Running"}}]}' >"$cluster/runner-pods.json"
printf '{"items": [%s, %s, %s]}\n' '{"status": {"succeeded": 1, "completionTime": "2026-12-27T11:30:00Z"}}' \
  '{"status": {"succeeded": 1, "completionTime": "2026-12-27T10:00:00Z"}}' '{"status": {"failed": 1}}' \
  >"$cluster/runner-jobs.json"
status || { cat "$out"; fail "status reported a problem on a healthy factory"; }
expect "Applications: 4, all Synced and Healthy"
expect "Forge:        forgejo Healthy, runner Healthy, buildkit Healthy"
expect "Runner:       connected, 1 pod(s) waiting for a job or running one (last fresh-pod job ended 30m ago)"
expect "Accounts:     last applied 5m ago"
expect "Backup:       not set up"
[ "$(wc -l <"$out")" -le 8 ] || fail "status is more than a few lines: $(cat "$out")"
set_apps "forgejo Synced Healthy" "buildkit OutOfSync Healthy" "forgejo-runner Synced Healthy"
echo '{"items": []}' >"$cluster/runner-pods.json"
if status; then fail "status reported nothing to look at"; fi
expect "1 not Synced and Healthy: buildkit (OutOfSync, Healthy)"
expect "Runner:       no pod right now (one starts when a job waits); last fresh-pod job ended 30m ago"
expect "Accounts:     off (no Application forge-config)"
printf '{"items": [{"status": {"failed": 1}}]}\n' >"$cluster/runner-jobs.json"
if status; then fail "status reported nothing to look at with failed runner Jobs"; fi
expect "Runner:       no pod right now, and 1 runner Job(s) failed"
rm "$cluster/runner-jobs.json"
set_apps "argocd Synced Healthy"
status || { cat "$out"; fail "status without a forge"; }
expect "Forge:        off (no Application forgejo)"
echo "forge-init and status: all tests passed"
