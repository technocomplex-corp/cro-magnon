#!/bin/sh
# Encrypts the forgejo dump written by the `dump` init container into the restic repository of
# the off-site bucket, then applies the retention. Runs in the restic image (docs/forge.md#backup).
set -eu

dump=/work/forgejo-dump.tar

# The dump is complete: its database export is in the archive.
test -s "$dump"
tar -tf "$dump" | grep -qx 'forgejo-db.sql'

# First run on an empty bucket: create the repository. A repository that exists but cannot be
# opened (wrong password, unreachable bucket) makes `init` fail too, so nothing is overwritten.
if ! restic cat config >/dev/null 2>&1; then
  echo "No restic repository yet: initialising it."
  restic init
fi

# Dated at the dump's start: what the forge held then is what the snapshot holds.
restic backup --host forge --tag forgejo-dump --time "$(cat /work/dump-started)" "$dump"
restic forget --host forge --tag forgejo-dump \
  --keep-daily "$KEEP_DAILY" --keep-weekly "$KEEP_WEEKLY" --prune
restic check
restic snapshots --host forge --tag forgejo-dump
