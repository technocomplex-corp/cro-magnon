#!/usr/bin/env bash
# Rolls a stateful service back to the copy taken before its last upgrade, and to the version it
# ran then (docs/backup.md#rollback): `technocomplex rollback SERVICE` runs it. Never automatic: a
# restore erases what the service stored since the copy, so the owner triggers it.
#
# Usage: rollback.sh SERVICE [--dry-run | --confirm] [--without-copy] [--timeout SECONDS]
#        rollback.sh SERVICE --finish [--dry-run]
#
#   SERVICE         the service's Argo CD Application (the forge: forgejo)
#   --dry-run       says what it would do, and what would be lost, and changes nothing
#   --confirm       needed to roll back
#   --without-copy  does not take a copy of what the service holds now first (when it cannot be
#                   taken: the new version does not even start)
#   --timeout       how long Argo CD's sync of the previous version may take (default 1800 s)
#   --finish        once Git no longer holds the new version: gives Argo CD's automatic sync back
#
# In order, data first and version after, with Argo CD's automatic sync held so that the new
# version cannot start on the restored data:
#   1. finds the record of the copy (the ConfigMap <service>-pre-upgrade that the pre-upgrade hook
#      writes, charts/backup), the service's restore (`backup.restore.script` of its declaration,
#      values/<service>/backup.yaml) and the deployment before the upgrade in the Application's
#      history (Argo CD keeps the last ten); refuses without them, and says what is lost;
#   2. takes a copy of what the service holds now (backup-now.sh, tags `pre-rollback`,
#      `<service>-<new version>`), so that nothing is lost for good (unless --without-copy);
#   3. holds the automatic sync of the service's Application and of those above it, root and the
#      instance's own (sync-hold.sh), and marks the rollback (ConfigMap <service>-rollback: the
#      pre-upgrade hook refuses the new version while the mark is there), with the step it is at:
#      run again after a failure, it resumes there (the data, or the version), without step 2;
#   4. runs the service's restore with the snapshot: it stops the service and puts the data back;
#   5. syncs the service's Application, once, to the revisions of its deployment before the
#      upgrade (Argo CD's rollback), which starts the previous version on the restored data.
# Then the owner reverts the version in Git (the instance's pin, or its values), and runs it again
# with --finish, which gives the automatic sync back (from the top: the instance's Application,
# root, the service's).
#
# Run it from the owner's machine (a service's restore may write in the current directory; the
# forge's runs in the cluster), with kubectl and yq, for example in the toolbox (`technocomplex rollback`).
# Environment: TECHNOCOMPLEX_CONTEXT (the kubeconfig context; empty: the current one),
# ARGOCD_NAMESPACE (argocd).
set -euo pipefail
shopt -s inherit_errexit

root="$(cd "$(dirname "$0")/../.." && pwd)"
context=${TECHNOCOMPLEX_CONTEXT:-}
argocd=${ARGOCD_NAMESPACE:-argocd}
hold=$root/scripts/backup/sync-hold.sh
initiator=technocomplex-rollback
fail() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '6,7p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
k() { kubectl ${context:+--context "$context"} "$@"; }

service='' dry_run=0 confirm=0 without_copy=0 finish=0 timeout=1800
while [ "$#" -gt 0 ]; do
  case $1 in
    --dry-run) dry_run=1 ;;
    --confirm) confirm=1 ;;
    --without-copy) without_copy=1 ;;
    --finish) finish=1 ;;
    --timeout)
      if [ "$#" -lt 2 ] || ! [[ $2 =~ ^[1-9][0-9]*$ ]]; then fail "--timeout: seconds"; fi
      timeout=$2; shift ;;
    -h | --help) usage ;;
    -*) fail "unknown option $1" ;;
    *) [ -z "$service" ] || usage; service=$1 ;;
  esac
  shift
done
[ -n "$service" ] || usage
[[ $service =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || fail "SERVICE: an Application's name"
[ "$dry_run" = 0 ] || [ "$confirm" = 0 ] || fail "--dry-run or --confirm, not both"
dry=()
[ "$dry_run" = 0 ] || dry=(--dry-run)

app_json=$(k --namespace "$argocd" get applications.argoproj.io "$service" -o json 2>/dev/null) \
  || fail "no Argo CD Application $service (namespace $argocd)"
ns=$(yq -p json '.spec.destination.namespace // ""' <<<"$app_json")
[ -n "$ns" ] || fail "the Application $service has no destination namespace"
# The data of a ConfigMap of the service's namespace as JSON, or nothing when it does not exist.
cm() {
  local json
  json=$(k --namespace "$ns" get configmap "$1" -o json 2>/dev/null) || return 0
  yq -p json -o json -I 0 '.data // {}' <<<"$json"
}
field() { yq -p json ".\"$2\" // \"\"" <<<"$1"; }
tagify() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' _; }

mark=$(cm "$service-rollback")

if [ "$finish" = 1 ]; then
  [ -n "$mark" ] || fail "no rollback of $service to finish (no ConfigMap $ns/$service-rollback)"
  echo "Giving Argo CD's automatic sync back, from the top of: $("$hold" chain "$service" | tac | xargs | sed 's/ / > /g')."
  "$hold" release "$service" ${dry[@]+"${dry[@]}"}
  [ "$dry_run" = 0 ] || exit 0
  cat <<EOF

Argo CD syncs from Git again. If Git holds $(field "$mark" to) again, nothing changes for $service.
If Git still holds $(field "$mark" rolledBackFrom), the pre-upgrade hook refuses it (alert
PreUpgradeCopyFailed) and $(field "$mark" to) keeps running: revert it in Git. Follow it with
  kubectl -n $argocd get applications.argoproj.io $service
  kubectl -n $ns get configmap $service-data-version -o jsonpath='{.data.version}'
The mark $ns/$service-rollback stays until an upgrade to another version replaces it; to upgrade to
$(field "$mark" rolledBackFrom) again on purpose, delete it first: kubectl -n $ns delete configmap $service-rollback
EOF
  exit 0
fi

# 1. The copy, the restore, the deployment before the upgrade.
record=$(cm "$service-pre-upgrade")
[ -n "$record" ] || fail "no copy of $service taken before an upgrade (no ConfigMap $ns/$service-pre-upgrade): nothing to
roll back to. The copy is taken when Argo CD syncs a new version of a service whose declaration names
its version (docs/backup.md#the-copy-before-an-upgrade)."
from=$(field "$record" from) to=$(field "$record" to) snapshot=$(field "$record" snapshot)
snapshot_date=$(field "$record" snapshotDate) taken=$(field "$record" takenAt)
[[ -n $from && -n $to && $snapshot =~ ^[0-9a-f]{8,64}$ && -n $taken ]] \
  || fail "the record $ns/$service-pre-upgrade is incomplete: $record"
# A rollback to this copy already marked: done, or stopped on the way (then it resumes where it
# stopped: the data, or the version).
resume=''
if [ -n "$mark" ] && [ "$(field "$mark" snapshot)" = "$snapshot" ]; then
  resume=$(field "$mark" step)
  [ "$resume" != "done" ] || fail "$service was rolled back to this copy already, on $(field "$mark" at): revert the version in Git,
then \`technocomplex rollback $service --finish\`"
  [[ $resume == restore || $resume == sync ]] || fail "the mark $ns/$service-rollback has no known step: $mark"
fi
data_version=$(field "$(cm "$service-data-version")" version)
[ "$data_version" = "$to" ] || { [ -n "$resume" ] && [ "$data_version" = "$from" ]; } \
  || fail "the copy was taken before the upgrade of $service from $from to $to, but
its data is at version ${data_version:-unknown} now: this copy is not the one to roll back to."
declaration=$root/values/$service/backup.yaml
restore=''
[ ! -f "$declaration" ] || restore=$(yq '.backup.restore.script // ""' "$declaration")
[ -n "$restore" ] || fail "$service declares no restore (backup.restore.script in values/$service/backup.yaml)"
[[ $restore != /* && $restore != *..* && -x $root/$restore ]] || fail "the restore of $service, $restore, is not a script of this repository"
# The deployment before the upgrade: the last one Argo CD made before the copy (the hook runs in the
# upgrade's sync, before it applies anything).
previous=$(TAKEN=$taken yq -p json -o json -I 0 \
  '[.status.history[]? | select(.deployedAt < strenv(TAKEN))] | sort_by(.id) | reverse | .[0] // ""' <<<"$app_json")
[[ -n $previous && $previous != '""' ]] || fail "Argo CD's history of $service no longer holds its deployment before the
upgrade (it keeps the last ten): sync it to that version by hand once the data is back (docs/backup.md#rollback)."
if [ "$(yq -p json 'has("sources")' <<<"$previous")" = true ]; then
  sync=$(yq -p json -o json -I 0 '{"sources": .sources, "revisions": .revisions}' <<<"$previous")
else
  sync=$(yq -p json -o json -I 0 '{"source": .source, "revision": .revision}' <<<"$previous")
fi
revisions=$(yq -p json '[.revisions[]?, .revision] | map(select(. != null)) | join(", ")' <<<"$previous")
since=$(k --namespace "$ns" get snapshots.k8up.io -o json 2>/dev/null \
  | SINCE=${snapshot_date:-$taken} yq -p json '[.items[]?.spec | select(.date > strenv(SINCE))] | sort_by(.date) | .[] | "    " + .date + "  " + .id' || true)
hours=$((($(date -u +%s) - $(date -u -d "$taken" +%s)) / 3600))

[ -z "$resume" ] || { echo "A rollback to this copy stopped on the way, on $(field "$mark" at): it resumes at the $resume."; without_copy=1; }
cat <<EOF
Rollback of $service (namespace $ns), from $to to $from:
  1. a copy of what $service holds now (tags pre-rollback, $(tagify "$service-$to"))$([ "$without_copy" = 0 ] || echo ': skipped, --without-copy')
  2. Argo CD's automatic sync held: $("$hold" chain "$service" | tac | xargs | sed 's/ / > /g')
  3. $restore $snapshot: the copy taken on $taken, before the upgrade
  4. $service synced once to its deployment of $(yq -p json '.deployedAt' <<<"$previous") (revisions $revisions),
     which starts $from on the restored data

LOST: everything $service stored since $taken (${hours} h ago): what its users and jobs wrote with $to.
EOF
if [ -n "$since" ]; then
  echo "K8up's snapshots taken since then hold some of it:"
  printf '%s\n' "$since"
fi
[ "$without_copy" = 1 ] || echo "The copy of step 1 keeps it, as a snapshot tagged pre-rollback (scripts/backup/snapshot-fetch.sh reads it)."
echo

if [ "$dry_run" = 1 ]; then
  echo "Dry run; the restore would do:"
  "$root/$restore" "$snapshot" --dry-run
  exit 0
fi
[ "$confirm" = 1 ] || fail "nothing done: give --confirm to roll back (or --dry-run)"

# 2. A copy of what it holds now.
if [ "$without_copy" = 0 ]; then
  "$root/scripts/backup/backup-now.sh" "$ns" "$service" --tag pre-rollback --tag "$(tagify "$service-$to")" \
    || fail "the copy of what $service holds now failed, and nothing else was done. When it cannot be taken (the
new version does not start), --without-copy rolls back without it, and loses what was written since $taken."
fi

# 3. Sync held, rollback marked, with the step it is at: a run stopped on the way resumes there.
"$hold" hold "$service"
step=${resume:-restore}
mark_step() {
  NAME="$service-rollback" NS="$ns" FROM="$to" TO="$from" SNAP="$snapshot" AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    SERVICE="$service" STEP="$1" yq -n '
    .apiVersion = "v1" | .kind = "ConfigMap"
    | .metadata = {"name": strenv(NAME), "namespace": strenv(NS), "labels": {"app.kubernetes.io/part-of": strenv(SERVICE), "app.kubernetes.io/component": "rollback"}}
    | .data = {"rolledBackFrom": strenv(FROM), "to": strenv(TO), "snapshot": strenv(SNAP), "at": strenv(AT), "step": strenv(STEP)}' \
    | k apply -f - >/dev/null
}
stopped() {
  local status=$?
  [ "$status" != 0 ] || return 0
  cat >&2 <<EOF

The rollback of $service stopped at the $step: Argo CD's automatic sync stays held, and the mark
$ns/$service-rollback keeps the pre-upgrade hook from applying $to. Fix the cause above, then run
\`technocomplex rollback $service --confirm\` again: it resumes at the $step.
EOF
  exit "$status"
}
trap stopped EXIT
mark_step "$step"
echo "Marked: the pre-upgrade hook refuses $to while $ns/$service-rollback is there."

# 4. The data.
if [ "$step" = restore ]; then
  "$root/$restore" "$snapshot" --confirm
  # What the data is now: the version the copy was taken with.
  k --namespace "$ns" patch configmap "$service-data-version" --type merge \
    --patch "$(V=$from yq -n -o json -I 0 '.data.version = strenv(V)')" >/dev/null
  step=sync
  mark_step sync
fi

# 5. The version: Argo CD's rollback to the deployment before the upgrade, hooks included.
# A margin for the clocks of this machine and of the cluster.
started=$(date -u -d '-2 minutes' +%Y-%m-%dT%H:%M:%SZ)
operation=$(SYNC=$sync WHO=$initiator WHY="rollback of $service from $to to $from" yq -n -o json -I 0 '
  .operation = {"initiatedBy": {"username": strenv(WHO)}, "info": [{"name": "Reason", "value": strenv(WHY)}],
    "sync": ((strenv(SYNC) | from_json) + {"syncStrategy": {"hook": {}}})}')
k --namespace "$argocd" patch applications.argoproj.io "$service" --type merge --patch "$operation" >/dev/null
echo "Argo CD syncs $service to its deployment before the upgrade (revisions $revisions); waiting up to ${timeout}s."
deadline=$((SECONDS + timeout))
phase=''
while [ "$SECONDS" -lt "$deadline" ]; do
  phase=$(k --namespace "$argocd" get applications.argoproj.io "$service" -o json | WHO=$initiator STARTED=$started yq -p json '
    select(has("operation") | not) | .status.operationState
    | select(.operation.initiatedBy.username == strenv(WHO) and .startedAt >= strenv(STARTED)) | .phase // ""' || true)
  case $phase in Succeeded | Failed | Error) break ;; esac
  sleep 5
done
case $phase in
  Succeeded) ;;
  Failed | Error)
    fail "Argo CD's sync of the previous version failed ($phase): kubectl -n $argocd get applications.argoproj.io $service -o yaml" ;;
  *) fail "Argo CD's sync of the previous version did not end within ${timeout}s: kubectl -n $argocd get applications.argoproj.io $service" ;;
esac
step="done"
mark_step "done"
trap - EXIT

cat <<EOF
Done: $service runs $from again, on its data of $taken; Argo CD's automatic sync stays held.
Next:
  1. check $service (its own checks: docs/backup.md#rollback);
  2. revert the version in Git: the instance's pull request that moved to $to (its pin of the factory
     release, or its values), merged, and on the branch Argo CD reads (its GitHub mirror, when it
     reads GitHub);
  3. technocomplex rollback $service --finish
EOF
