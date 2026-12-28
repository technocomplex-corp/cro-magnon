#!/usr/bin/env bash
# The forge's restore of a snapshot of its K8up backup, up to Forgejo stopped on the restored volume
# (docs/forge.md#restore, steps 1 to 4): the snapshot fetched to this machine, laid out as the
# volume's content, Forgejo stopped, the volume replaced. It does not start Forgejo: `forge-volume.sh
# start` does, or `technocomplex rollback forgejo`, which declares this script as the forge's
# restore (values/forgejo/backup.yaml) and starts the version the snapshot was taken with.
#
# Usage: restore-snapshot.sh SNAPSHOT --confirm [--dry-run]
#
#   SNAPSHOT   a snapshot ID of the forge's backup (or `latest`)
#   --confirm  needed to stop Forgejo and replace its volume: everything the forge stored since
#              the snapshot is lost
#   --dry-run  says what it would do and changes nothing
#
# Files, in the current directory (as large as the forge's data, twice): forgejo-<id>-dump.tar and
# forgejo-<id>-volume.tar, with their .sha256; kept when they are there already and match their
# checksum, so that a run cut short starts again where it stopped (never for `latest`).
# Run it from the owner's machine, with kubectl, yq and python3, for example in the toolbox.
set -euo pipefail
shopt -s inherit_errexit

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
namespace=${FORGE_NAMESPACE:-forgejo}
fail() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '8p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

snapshot='' confirm=0 dry_run=0
for arg in "$@"; do
  case $arg in
    --confirm) confirm=1 ;;
    --dry-run) dry_run=1 ;;
    -*) usage ;;
    *) [ -z "$snapshot" ] || usage; snapshot=$arg ;;
  esac
done
[ -n "$snapshot" ] || usage
[[ $snapshot == latest || $snapshot =~ ^[0-9a-f]{8,64}$ ]] || fail "SNAPSHOT: a snapshot ID or latest"
[ "$confirm" = 1 ] || [ "$dry_run" = 1 ] \
  || fail "the restore stops Forgejo and replaces its volume, losing what the forge stored since the snapshot: give --confirm"

dump="forgejo-${snapshot:0:12}-dump.tar"
volume="forgejo-${snapshot:0:12}-volume.tar"
# `latest` names no snapshot for good: its files are never reused.
checked() { [ "$snapshot" != latest ] && [ -f "$1" ] && [ -f "$1.sha256" ] && sha256sum --check --quiet "$1.sha256" 2>/dev/null; }

if [ "$dry_run" = 1 ]; then
  echo "would fetch the snapshot $snapshot to $PWD/$dump (scripts/backup/snapshot-fetch.sh), unless it is there"
  echo "would lay it out as the volume's content, $PWD/$volume (forge-volume.sh from-dump), unless it is there"
  "$here/forge-volume.sh" stop --dry-run
  echo "would replace the volume with $volume (forge-volume.sh restore --confirm), Forgejo left stopped"
  exit 0
fi

if checked "$dump"; then
  echo "The snapshot is here already: $dump."
else
  rm -f "$dump" "$dump.sha256"
  "$root/scripts/backup/snapshot-fetch.sh" "$namespace" forgejo "$snapshot" "$dump"
fi
if checked "$volume"; then
  echo "The volume's content is here already: $volume."
else
  rm -f "$volume" "$volume.sha256"
  "$here/forge-volume.sh" from-dump "$dump" "$volume"
fi
"$here/forge-volume.sh" stop
"$here/forge-volume.sh" restore "$volume" --confirm
echo "Forgejo's volume holds the snapshot $snapshot; Forgejo is stopped."
