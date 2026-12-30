#!/bin/sh
# Prints a tar of Orca's home on stdout: the backup command K8up runs in the runtime's container
# (docs/dev.md#backup), as Orca's user, so that it reads every file of the home (its private keys
# and logins included), while Orca runs. Restic deduplicates it from one night to the next.
#
# A live home: a file that changes or disappears while tar reads it is copied as tar found it, or
# left out, and tar says so (exit status 1); that is not a failure. Any other error is, a file it
# cannot read included (exit status 2).
set -u
cd "$HOME" || exit 2
tar --create --file=- --one-file-system --exclude-caches \
  --warning=no-file-changed --warning=no-file-removed --warning=no-file-ignored \
{{- range .Values.homeBackup.excludes }}
  --exclude={{ . | squote }} \
{{- end }}
  .
status=$?
[ "$status" -le 1 ] || exit "$status"
exit 0
