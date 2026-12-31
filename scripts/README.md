# scripts

Scripts the owner, or the `technocomplex` command, runs from their machine. They never change the
cluster by themselves unless their header says so.

| Script | What it does |
| --- | --- |
| [`forge/buildkit-certs.sh`](forge/buildkit-certs.sh) | Generates the mutual TLS material of the forge's BuildKit service, to copy into the secret store (see [docs/forge.md](../docs/forge.md#buildkit-certificates)) |
| [`forge/forge-tokens.py`](forge/forge-tokens.py) | Issues the forge tokens of the factory's accounts, with the scopes of their role, into files for the secret store (see [docs/forge.md](../docs/forge.md#tokens)); it changes the forge's tokens (and creates the account `registry` when missing), nothing else |
| [`forge/forge-variable.py`](forge/forge-variable.py) | Reads or writes an Actions variable of a forge repository as the local admin: the audience of the `images` workflow's Authorized Integration (see [docs/forge.md](../docs/forge.md#the-tools-image)) |
| [`forge/publish-integration-args.sh`](forge/publish-integration-args.sh) | The arguments of the publication's Authorized Integration (see [docs/forge.md](../docs/forge.md#the-tools-image)): run by `technocomplex forge-accounts` in Forgejo's pod, and by the permission tests against a throwaway Forgejo |
| [`ci/publish-image.sh`](ci/publish-image.sh) | Publishes an image of `images/` to the forge's registry from the `images` workflow, logged in with the job's OpenID Connect token (see [docs/forge.md](../docs/forge.md#the-tools-image)) |
| [`forge/forge-volume.sh`](forge/forge-volume.sh) | A cold copy of Forgejo's volume by hand: stops Forgejo (Argo CD's automatic sync held), copies its whole volume to a tar on the owner's machine, puts it back, starts Forgejo again (see [docs/forge.md](../docs/forge.md#upgrade)); for a restore, lays a dump of the forge's backup out as the volume's content first (`from-dump`, [docs/forge.md](../docs/forge.md#restore)); it changes the cluster, as its header says |
| [`forge/restore_layout.py`](forge/restore_layout.py) | Lays a `forgejo dump` out as the content of Forgejo's volume, the database rebuilt from its SQL export (called by the restore Job's `restore_in_cluster.py`, and by `forge-volume.sh from-dump`) |
| [`backup/backup-now.sh`](backup/backup-now.sh) | A K8up backup of a service now, from its Schedule, with tags of its own; prints the snapshot's ID (see [docs/backup.md](../docs/backup.md#a-backup-now)); it creates the Backup |
| [`backup/snapshot-fetch.sh`](backup/snapshot-fetch.sh) | A snapshot of a service's K8up backup to the owner's machine, checked against restic's own checksum (see [docs/backup.md](../docs/backup.md#restore)); it starts and deletes a helper pod |
| [`backup/rollback.sh`](backup/rollback.sh) | `technocomplex rollback`: a stateful service back to its copy taken before its last upgrade, then to its previous version, Argo CD's automatic sync held (see [docs/backup.md](../docs/backup.md#rollback)); it changes the cluster, as its header says |
| [`backup/sync-hold.sh`](backup/sync-hold.sh) | Holds and gives back Argo CD's automatic sync of an Application and of those above it, the instance's own included (see [docs/backup.md](../docs/backup.md#automatic-sync-held)) |
| [`forge/restore-snapshot.sh`](forge/restore-snapshot.sh) | The forge's restore of a snapshot, inside the cluster (a Job runs [`forge/restore_in_cluster.py`](forge/restore_in_cluster.py)), up to Forgejo stopped on the restored volume, the restore `technocomplex rollback forgejo` runs (see [docs/forge.md](../docs/forge.md#restore)); it changes the cluster |
