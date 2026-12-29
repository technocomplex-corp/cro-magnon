#!/usr/bin/env bash
# A backup now, outside a service's schedule (docs/backup.md#a-backup-now): creates a K8up Backup
# from a Schedule (its repository, pod configuration and backup settings), with tags of its own,
# waits until it ends, and prints the snapshot it wrote. It changes the cluster: it creates the
# Backup (K8up then runs its Jobs), nothing else.
#
# Usage: backup-now.sh NAMESPACE SCHEDULE [--tag TAG]... [--name NAME] [--timeout SECONDS] [--pod-wait SECONDS] [--dry-run]
#
#   NAMESPACE, SCHEDULE  the K8up Schedule whose settings the Backup takes (the forge: forgejo forgejo)
#   --tag TAG            a tag of the snapshot, instead of `manual` (repeatable). The Schedule's own
#                        tags are kept but `scheduled`: the Schedule's prune only forgets snapshots
#                        tagged `scheduled`, so this one stays until it is forgotten by hand. A tag
#                        is letters, digits, '.', '_' and '-' (for example pre-upgrade,
#                        forgejo-15.0.14). The Backup's name is a tag too, which only its snapshot
#                        carries.
#   --name NAME          the Backup's name (default <schedule>-manual-<UTC time>)
#   --timeout SECONDS    how long to wait (default: the Schedule's activeDeadlineSeconds, or 3 h)
#   --pod-wait SECONDS   how long to wait for something to back up (default 300), below
#   --dry-run            prints the Backup and changes nothing
#
# The Backup carries the Schedule's label `k8up.io/schedule-name`: K8up counts it with the
# Schedule's own backups, so a success clears K8upBackupMissing and a failure raises K8upJobFailed
# (docs/backup.md#alerts). On success, the last line is `snapshot <id> <date> <path>`: the ID a
# restore takes (scripts/backup/snapshot-fetch.sh, docs/backup.md#restore).
#
# Something to back up first: K8up marks a Backup Succeeded with the message `nothing to backup`
# when it finds neither a Running pod with a backup command (annotation `k8up.io/backupcommand`)
# nor a volume annotated `k8up.io/backup: "true"` among those the Schedule's `labelSelectors`
# select; restic then never runs. That happens while the service's pod is being replaced (a
# Deployment with the Recreate strategy, Forgejo's). So the script waits up to --pod-wait for such a
# pod (Running, not being deleted) or volume (Bound) before it creates the Backup, and fails if
# there is none; and it fails on a Backup that ends `nothing to backup` all the same.
#
# Run it from the owner's machine, with kubectl and yq, for example in the toolbox:
#   technocomplex shell /run/technocomplex/ai-factory/scripts/backup/backup-now.sh forgejo forgejo
# Environment: TECHNOCOMPLEX_CONTEXT (the kubeconfig context; empty: the current one).
set -euo pipefail
shopt -s inherit_errexit

context=${TECHNOCOMPLEX_CONTEXT:-}
fail() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '7p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
k() { kubectl ${context:+--context "$context"} "$@"; }

[ "$#" -ge 2 ] || usage
namespace=$1 schedule=$2
shift 2
tags=() name='' timeout='' pod_wait=300 dry_run=''
while [ "$#" -gt 0 ]; do
  case $1 in
    --tag | --name | --timeout | --pod-wait)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then fail "$1 needs a value"; fi
      case $1 in
        --tag)
          [[ $2 =~ ^[A-Za-z0-9._-]+$ ]] || fail "--tag: letters, digits, '.', '_' and '-'"
          [ "$2" != scheduled ] || fail "--tag scheduled: the Schedule's prune would forget it"
          tags+=("$2") ;;
        --name) [[ $2 =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || fail "--name: a Kubernetes name"; name=$2 ;;
        --timeout) [[ $2 =~ ^[1-9][0-9]*$ ]] || fail "--timeout: seconds"; timeout=$2 ;;
        --pod-wait) [[ $2 =~ ^(0|[1-9][0-9]*)$ ]] || fail "--pod-wait: seconds"; pod_wait=$2 ;;
      esac
      shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    *) usage ;;
  esac
done
[ "${#tags[@]}" -gt 0 ] || tags=(manual)
[ -n "$name" ] || name="$schedule-manual-$(date -u +%Y%m%d-%H%M%S)"

spec_file=$(mktemp)
logs_dir=$(mktemp -d)
trap 'rm -rf "$spec_file" "$logs_dir"' EXIT
k -n "$namespace" get schedules.k8up.io "$schedule" -o yaml >"$spec_file" \
  || fail "no K8up Schedule $namespace/$schedule"
# The Backup: the Schedule's backup settings without its timing, with the Schedule's repository and
# pod configuration where the backup settings do not set their own, and the tags above.
# shellcheck disable=SC2016 # $s is yq's variable
backup=$(TAGS="${tags[*]}" NAME="$name" SCHEDULE="$schedule" NAMESPACE="$namespace" yq '
  .spec as $s
  | {
      "apiVersion": "k8up.io/v1",
      "kind": "Backup",
      "metadata": {
        "name": strenv(NAME),
        "namespace": strenv(NAMESPACE),
        "labels": {"k8up.io/schedule-name": strenv(SCHEDULE)}
      },
      "spec": (($s.backup // {}) | del(.schedule) | del(.concurrentRunsAllowed))
    }
  | .spec.backend = (.spec.backend // $s.backend)
  | .spec.podConfigRef = (.spec.podConfigRef // $s.podConfigRef)
  | .spec.podSecurityContext = (.spec.podSecurityContext // $s.podSecurityContext)
  | .spec.tags = (((.spec.tags // []) - ["scheduled"]) + (strenv(TAGS) | split(" ")) + [strenv(NAME)] | unique)
  | del(.. | select(. == null))
' "$spec_file")
[ "$(yq '.spec.backend != null' <<<"$backup")" = true ] || fail "the Schedule $namespace/$schedule has no backend"

if [ -n "$dry_run" ]; then
  echo "Would create, then wait for:"
  printf '%s\n' "$backup"
  exit 0
fi
[ -n "$timeout" ] || timeout=$(yq '.spec.backup.activeDeadlineSeconds // 10800' "$spec_file")

# The label selectors of the Backup, as kubectl's -l strings: K8up takes the pods and volumes that
# any of them selects, or all of the namespace's without any (an empty string: no -l).
# shellcheck disable=SC2016 # yq's own syntax
selectors=$(yq -r '.spec.labelSelectors // [{}] | .[] | [
    ((.matchLabels // {}) | to_entries | .[] | .key + "=" + .value),
    ((.matchExpressions // []) | .[] |
      (if .operator == "In" then .key + " in (" + (.values | join(",")) + ")"
       elif .operator == "NotIn" then .key + " notin (" + (.values | join(",")) + ")"
       elif .operator == "Exists" then .key
       elif .operator == "DoesNotExist" then "!" + .key
       else error("unknown operator " + .operator + " of " + .key) end))
  ] | join(",")' <<<"$backup") || fail "the Schedule's labelSelectors cannot be read as K8up reads them"
# What K8up would back up now: a Running pod (not being deleted) with a backup command, or a Bound
# volume annotated for backup, among those the selectors select. Prints their names; fails when
# kubectl does (no access is not "nothing to back up").
backup_targets() {
  local selector pods pvcs
  while IFS= read -r selector; do
    pods=$(k -n "$namespace" get pods ${selector:+-l "$selector"} -o json) || return 1
    pvcs=$(k -n "$namespace" get persistentvolumeclaims ${selector:+-l "$selector"} -o json) || return 1
    yq -p json -r '.items[]
      | select(.status.phase == "Running" and .metadata.deletionTimestamp == null
        and .metadata.annotations["k8up.io/backupcommand"] != null) | "pod/" + .metadata.name' <<<"$pods"
    yq -p json -r '.items[]
      | select(.status.phase == "Bound" and .metadata.annotations["k8up.io/backup"] == "true")
      | "persistentvolumeclaim/" + .metadata.name' <<<"$pvcs"
  done <<<"$selectors"
}
pod_deadline=$((SECONDS + pod_wait))
while :; do
  targets=$(backup_targets) || fail "cannot list the pods and volumes of $namespace (kubectl's error above): no Backup was created"
  [ -z "$targets" ] || break
  [ "$SECONDS" -lt "$pod_deadline" ] || fail "nothing for K8up to back up in $namespace: no Running pod with the annotation
k8up.io/backupcommand (and no Bound volume annotated k8up.io/backup) matches the Schedule's labelSelectors ($(tr '\n' ' ' <<<"$selectors"| sed 's/ $//')),
after ${pod_wait}s. Is the service's pod running? kubectl -n $namespace get pods. No Backup was created."
  echo "Waiting for a pod of $namespace/$schedule to back up (its pod may be restarting)..."
  sleep 5
done
echo "To back up: $(sort -u <<<"$targets" | tr '\n' ' ' | sed 's/ $//')."

snapshot_ids() { k -n "$namespace" get snapshots.k8up.io -o yaml | yq '[.items[].spec.id] | sort | join(" ")'; }
# The snapshots K8up lists before this Backup: its own is the one that appears after it.
before=" $(snapshot_ids) "
printf '%s\n' "$backup" | k create -f - >/dev/null
echo "Backup $namespace/$name created (tags: $(yq '.spec.tags | join(",")' <<<"$backup")); waiting up to ${timeout}s."
deadline=$((SECONDS + timeout))
jobs_of() { k -n "$namespace" get jobs -l "k8up.io/owned-by=backup_$name" -o name 2>/dev/null || true; }
# The logs of the Backup's job pods, kept as they run: K8up's jobs restart their container on a
# failure and Kubernetes deletes the pod once the Job gives up, with its logs (restic's errors: a
# repository it cannot reach or open, a backup command that fails). Read only from a pod whose
# container has restarted or ended (a healthy backup costs two calls a poll), kept when not empty.
save_logs() {
  local job pod file
  for job in $(jobs_of); do
    for pod in $(k -n "$namespace" get pods -l "job-name=${job#job/}" -o json 2>/dev/null | yq -p json -r '.items[]
        | select(.status.phase == "Failed" or ([.status.containerStatuses[]? | select(.restartCount > 0 or .state.terminated)] | length > 0))
        | .metadata.name' 2>/dev/null || true); do
      file="$logs_dir/$pod"
      pod="pod/$pod"
      if k -n "$namespace" logs "$pod" --all-containers --tail=100 > "$file.new" 2>/dev/null && [ -s "$file.new" ]; then
        mv "$file.new" "$file.log"
      fi
      if k -n "$namespace" logs "$pod" --all-containers --previous --tail=100 > "$file.new" 2>/dev/null && [ -s "$file.new" ]; then
        mv "$file.new" "$file.previous.log"
      fi
      rm -f "$file.new"
    done
  done
}
print_logs() {
  local file
  # The earlier attempts first, then the last ones.
  for file in "$logs_dir"/*.previous.log; do
    [ -e "$file" ] || continue
    echo "--- $(basename "$file" .previous.log), an earlier attempt, last lines:" >&2
    cat "$file" >&2
  done
  for file in "$logs_dir"/*.log; do
    if [ ! -e "$file" ] || [[ $file == *.previous.log ]]; then continue; fi
    echo "--- $(basename "$file" .log), last lines:" >&2
    cat "$file" >&2
  done
}
reason=''
while [ "$SECONDS" -lt "$deadline" ]; do
  reason=$(k -n "$namespace" get backups.k8up.io "$name" \
    -o jsonpath='{.status.conditions[?(@.type=="Completed")].reason}' 2>/dev/null || true)
  case $reason in Succeeded | Failed) break ;; esac
  save_logs
  sleep 10
done
case $reason in
  Succeeded)
    # K8up's Backup with no job (nothing selected when it started): restic never ran.
    message=$(k -n "$namespace" get backups.k8up.io "$name" \
      -o jsonpath='{.status.conditions[?(@.type=="Completed")].message}' 2>/dev/null || true)
    # K8up 2.16 says `nothing to backup`; matched loosely, in case a later version words it otherwise.
    [[ ${message,,} != *'nothing to back'* ]] \
      || fail "the Backup $namespace/$name ended 'nothing to backup': K8up found no pod or volume to back up when it
started (the service's pod restarting?), and wrote no snapshot. Run it again once the pod is Running." ;;
  Failed)
    save_logs
    print_logs
    fail "the Backup $namespace/$name failed (the last lines of its job pods above, if any were caught;
kubectl -n $namespace get jobs -l k8up.io/owned-by=backup_$name)" ;;
  *)
    print_logs
    fail "the Backup $namespace/$name did not end within ${timeout}s: kubectl -n $namespace describe backups.k8up.io $name" ;;
esac

# The snapshot it wrote: the one K8up lists now and did not before (it syncs its Snapshot
# resources at the end of each backup, sometimes after the Backup ends). Another backup of the same
# repository ending meanwhile would add a second one: then the Backup's own tag tells them apart.
echo "Backup $namespace/$name succeeded."
new=()
for _ in $(seq 30); do
  new=()
  for id in $(snapshot_ids); do [[ $before == *" $id "* ]] || new+=("$id"); done
  [ "${#new[@]}" = 0 ] || break
  sleep 5
done
case ${#new[@]} in
  0) fail "K8up lists no new snapshot after the Backup: kubectl -n $namespace get snapshots.k8up.io" ;;
  1) ;;
  *) fail "K8up lists ${#new[@]} new snapshots (${new[*]}): another backup ended meanwhile. This Backup's is
the one tagged $name: restic snapshots --tag $name, with the values of the Secret k8up-repo" ;;
esac
k -n "$namespace" get snapshots.k8up.io -o yaml | ID="${new[0]}" yq '.items[] | select(.spec.id == strenv(ID))
  | "snapshot " + .spec.id + " " + .spec.date + " " + (.spec.paths | join(","))'
