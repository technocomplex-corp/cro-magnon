# memory

The agents' [shared memory](../../docs/memory.md): Outline with its own PostgreSQL. Valkey, which
Outline needs for its queues, runs in the same pod and keeps nothing. Every container runs as a
non-root user, on a read-only file system.

It is in-house because Outline has no official chart.

## What the instance provides

- `applications.memory.enabled=true` on the root application;
- `host` and the `oidc` URLs and client ID, in its values for `memory`. The SSO client's redirect
  URL is `https://<host>/auth/oidc.callback`;
- in the `memory` namespace, the Secrets `memory` (`secretKey`, `utilsSecret`,
  `databasePassword`) and `memory-sso` (`clientSecret`).

Keep a copy of `secretKey`: it encrypts some columns of the database, and a dump restored with
another key loses them.

## Backup and restore

Every night, a dump of the database and an archive of the files go to the volume
`memory-backup`; the last 7 are kept. They are on the same disk as the data: they protect from a
mistake or a failed upgrade, not from the loss of the disk.

To restore, turn off the automatic sync of the `memory` Application, scale the `memory` Deployment
to 0, then from a pod that mounts the backup volume, with `PGHOST=memory-db`, `PGUSER=outline` and
`PGPASSWORD` set:

```sh
dropdb outline && createdb outline
pg_restore --exit-on-error --dbname=outline /backup/<date>/database.dump
tar -xzf /backup/<date>/files.tar.gz -C /files
```

A new major version of PostgreSQL cannot read the data of the previous one: dump, change the
version with an empty volume, then restore.
