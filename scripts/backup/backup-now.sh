#!/usr/bin/env bash
# A backup now, outside a service's schedule (docs/backup.md#a-backup-now): creates a K8up Backup
# from a Schedule (its repository, pod configuration and backup settings), with tags of its own,
# waits until it ends, and prints the snapshot it wrote. It changes the cluster: it creates the
# Backup (K8up then runs its Jobs), nothing else.
#
# Usage: backup-now.sh NAMESPACE SCHEDULE [--tag TAG]... [--name NAME] [--timeout SECONDS] [--dry-run]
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
#   --dry-run            prints the Backup and changes nothing
#
# The Backup carries the Schedule's label `k8up.io/schedule-name`: K8up counts it with the
# Schedule's own backups, so a success clears K8upBackupMissing and a failure raises K8upJobFailed
# (docs/backup.md#alerts). On success, the last line is `snapshot <id> <date> <path>`: the ID a
# restore takes (scripts/backup/snapshot-fetch.sh, docs/backup.md#restore).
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
tags=() name='' timeout='' dry_run=''
while [ "$#" -gt 0 ]; do
  case $1 in
    --tag | --name | --timeout)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then fail "$1 needs a value"; fi
      case $1 in
        --tag)
          [[ $2 =~ ^[A-Za-z0-9._-]+$ ]] || fail "--tag: letters, digits, '.', '_' and '-'"
          [ "$2" != scheduled ] || fail "--tag scheduled: the Schedule's prune would forget it"
          tags+=("$2") ;;
        --name) [[ $2 =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || fail "--name: a Kubernetes name"; name=$2 ;;
        --timeout) [[ $2 =~ ^[1-9][0-9]*$ ]] || fail "--timeout: seconds"; timeout=$2 ;;
      esac
      shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    *) usage ;;
  esac
done
[ "${#tags[@]}" -gt 0 ] || tags=(manual)
[ -n "$name" ] || name="$schedule-manual-$(date -u +%Y%m%d-%H%M%S)"

spec_file=$(mktemp)
trap 'rm -f "$spec_file"' EXIT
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

snapshot_ids() { k -n "$namespace" get snapshots.k8up.io -o yaml | yq '[.items[].spec.id] | sort | join(" ")'; }
# The snapshots K8up lists before this Backup: its own is the one that appears after it.
before=" $(snapshot_ids) "
printf '%s\n' "$backup" | k create -f - >/dev/null
echo "Backup $namespace/$name created (tags: $(yq '.spec.tags | join(",")' <<<"$backup")); waiting up to ${timeout}s."
deadline=$((SECONDS + timeout))
reason=''
while [ "$SECONDS" -lt "$deadline" ]; do
  reason=$(k -n "$namespace" get backups.k8up.io "$name" \
    -o jsonpath='{.status.conditions[?(@.type=="Completed")].reason}' 2>/dev/null || true)
  case $reason in Succeeded | Failed) break ;; esac
  sleep 10
done
jobs_of() { k -n "$namespace" get jobs -l "k8up.io/owned-by=backup_$name" -o name 2>/dev/null || true; }
case $reason in
  Succeeded) ;;
  Failed)
    for job in $(jobs_of); do k -n "$namespace" logs "$job" --tail=50 >&2 || true; done
    fail "the Backup $namespace/$name failed (its Jobs' last lines above)" ;;
  *) fail "the Backup $namespace/$name did not end within ${timeout}s: kubectl -n $namespace describe backups.k8up.io $name" ;;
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
