#!/bin/sh
# Fetches one snapshot of the forgejo dump (SNAPSHOT: a snapshot ID, default `latest`) into
# /work, with its metadata. Runs in the restic image (docs/forge.md#restore).
set -eu

snapshot="${SNAPSHOT:-latest}"
restic snapshots --json --host forge --tag forgejo-dump "$snapshot" > /work/snapshot.json
echo "Snapshot: $(cat /work/snapshot.json)"
# The path inside the snapshot is the path the backup read the dump from.
restic dump --host forge --tag forgejo-dump "$snapshot" /work/forgejo-dump.tar > /work/dump.part
mv /work/dump.part /work/forgejo-dump.tar
ls -l /work/forgejo-dump.tar
