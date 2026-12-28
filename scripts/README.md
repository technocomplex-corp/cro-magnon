# scripts

Scripts the owner, or the `technocomplex` command, runs from their machine. They never change the
cluster by themselves unless their header says so.

| Script | What it does |
| --- | --- |
| [`forge/buildkit-certs.sh`](forge/buildkit-certs.sh) | Generates the mutual TLS material of the forge's BuildKit service, to copy into the secret store (see [docs/forge.md](../docs/forge.md#buildkit-certificates)) |
| [`forge/forge-tokens.py`](forge/forge-tokens.py) | Issues the forge tokens of the factory's accounts, with the scopes of their role, into files for the secret store (see [docs/forge.md](../docs/forge.md#tokens)); it changes the forge's tokens, nothing else |
| [`forge/forge-volume.sh`](forge/forge-volume.sh) | Before a Forgejo upgrade that cannot be undone: stops Forgejo (Argo CD's automatic sync off), copies its whole volume to a tar on the owner's machine, puts it back if the upgrade fails, starts Forgejo again (see [docs/forge.md](../docs/forge.md#upgrade)); for a restore, lays a dump of the forge's backup out as the volume's content first (`from-dump`, [docs/forge.md](../docs/forge.md#restore)); it changes the cluster, as its header says |
| [`forge/restore_layout.py`](forge/restore_layout.py) | Lays a `forgejo dump` out as the content of Forgejo's volume, the database rebuilt from its SQL export (called by `forge-volume.sh from-dump`) |
| [`backup/backup-now.sh`](backup/backup-now.sh) | A K8up backup of a service now, from its Schedule, with tags of its own; prints the snapshot's ID (see [docs/backup.md](../docs/backup.md#a-backup-now)); it creates the Backup |
| [`backup/snapshot-fetch.sh`](backup/snapshot-fetch.sh) | A snapshot of a service's K8up backup to the owner's machine, the first step of a restore (see [docs/backup.md](../docs/backup.md#restore)); it starts and deletes a helper pod |
