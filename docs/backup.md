# Backups

The factory's backup tool is [K8up](https://k8up.io/) (Apache-2.0), an operator built on
[restic](https://restic.net/). Every service that keeps data declares its backup the same way, in
one file of its own, versioned in Git and deployed by Argo CD, to **its own Cloudflare R2 bucket**
with **its own token** limited to that bucket. The forge is the first service declared this way,
and nothing in the factory treats it differently ([forge.md](forge.md#backup)).

Decided by the owner on 2026-12-28: scenario B of transformation 002 (one standard tool for every
backup to R2, instead of a home-made backup per service); scenarios A (keep the home-made backup)
and C (Velero) were set aside. It replaces the forge's home-made `forge-backup` chart; and no
monthly restore test (owner, 2026-12-28): each service's restore is documented and tried once when
its backups are turned on.

| Part | Where | What it does |
| --- | --- | --- |
| `k8up` Application | K8up's official chart (`k8up-io/k8up`), [`values/k8up/values.yaml`](../values/k8up/values.yaml); namespace `k8up` (`restricted`), wave -10 | The operator and its CRDs; off by default |
| A service's declaration | `values/<name>/backup.yaml`, turned on with `applications.<name>.backup: true` | Its consistent copy (if it needs one) and its backup settings |
| [`charts/backup`](../charts/backup/) | One more source of the service's Application | Its K8up `Schedule` (backup, check, prune), the `PodConfig` of its jobs, its repository's ExternalSecret |
| Common alerts | [`charts/factory-monitoring`](../charts/factory-monitoring/templates/k8up.yaml), rendered only where K8up's CRDs exist | K8up's metrics scraped; `K8upBackupMissing`, `K8upJobFailed` for every declared service |
| Scripts | [`scripts/backup/`](../scripts/backup/) | `backup-now.sh` (a backup now), `snapshot-fetch.sh` (a snapshot to the owner's machine, the first step of a restore) |

## Declare a service's backup

A service adds one file, `values/<name>/backup.yaml` (`<name>`: its Application), and nothing
else. The app of apps reads it twice when the instance sets `applications.<name>.backup: true`:

- **the service's own chart** takes it on top of its defaults, for the service's **consistent
  copy**, when it needs one: the annotation `k8up.io/backupcommand` on its pod, a command that
  prints a consistent copy of its data (a database dump), which K8up runs inside the service's
  container (`k8up.io/backupcommand-container`) and streams into restic as one file
  `/<namespace>-<container><k8up.io/file-extension>`. Data that is consistent on disk at any time
  is copied as files instead: its volume annotated `k8up.io/backup: "true"` (K8up copies only the
  annotated volumes, `k8up.skipWithoutAnnotation`), read-only, from a pod on the volume's node (a
  `local-path` volume is ReadWriteOnce);
- **[`charts/backup`](../charts/backup/values.yaml)** takes its `backup` section: `storePrefix`
  (its keys in the store, required), `podSelector` (the labels of its pods, required: K8up runs
  their backup command and copies their annotated volumes, never every pod of the namespace), and,
  if the defaults do not suit it, `schedule` (nightly at 02:17), `checkSchedule` and
  `pruneSchedule` (weekly, Sundays 05:43 and 06:13, after the night's backup has surely ended:
  each needs the repository's exclusive lock), `keepDaily` and `keepWeekly` (7 and 4),
  `activeDeadlineSeconds` (3 h), `resources`. It renders, in the service's namespace:
  - the K8up **Schedule** `<name>`: the backup, `restic check` and `restic prune` (the retention
    of its `scheduled` snapshots), each run by K8up as a Job;
  - the **PodConfig** `<name>-backup` of those Jobs' pods: Pod Security `restricted` (the
    namespace enforces it): no privilege escalation, every capability dropped, `RuntimeDefault`
    seccomp, as K8up's image user (65532);
  - with External Secrets, the **ExternalSecret** of its repository, the Secret `k8up-repo`
    (below); without, the instance creates that Secret itself.

The instance may change the `backup` section in its own `<name>/backup.yaml`. For example, the
forge's declaration ([`values/forgejo/backup.yaml`](../values/forgejo/backup.yaml)):

```yaml
gitea:                      # Forgejo's chart: the annotations of its pod
  podAnnotations:
    k8up.io/backupcommand: forgejo dump --type tar --file - --tempdir /tmp --skip-log --skip-index --skip-repo-archives
    k8up.io/backupcommand-container: forgejo
    k8up.io/file-extension: .tar
backup:                     # charts/backup
  storePrefix: FORGE_BACKUP
  podSelector:
    app.kubernetes.io/name: forgejo
    app.kubernetes.io/instance: forgejo
```

**Its repository**: one R2 bucket per service, one R2 API token per service with *Object Read &
Write* on that bucket only. The restic repository is the bucket's root,
`s3:https://<account-id>.r2.cloudflarestorage.com/<bucket>`, encrypted with the service's own
restic password; K8up's first backup initialises it. Its Secret `k8up-repo`, in the service's
namespace (one backed-up service per namespace, which the app of apps enforces: K8up's operator
reads the bucket from the Secret of that name, `k8up.repositorySecretName` of the `k8up`
Application):

| Key of `k8up-repo` | Store key | Copy in the password manager |
| --- | --- | --- |
| `S3_ENDPOINT` | `<storePrefix>_S3_ENDPOINT`: `https://<account-id>.r2.cloudflarestorage.com` | Yes |
| `S3_BUCKET` | `<storePrefix>_S3_BUCKET`: the bucket's name | Yes |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | `<storePrefix>_ACCESS_KEY_ID`, `<storePrefix>_SECRET_ACCESS_KEY`: the bucket's token | Yes |
| `RESTIC_PASSWORD` | `<storePrefix>_RESTIC_PASSWORD`: generated, never typed | Yes: without it, no snapshot can be read |

The service's owner command writes them, asking for the bucket and the token without echo and
generating the password, never on a command line: for the forge, `technocomplex forge-secrets`
([factory command](factory-command.md#technocomplex-forge-secrets)).

**Snapshots**: host = the namespace, tagged with the service's name and `scheduled`. The prune
forgets only `scheduled` snapshots: a snapshot taken by hand keeps until it is forgotten by hand.

No hostPath, no privileged pod: K8up's pods mount the annotated volume, or reach the service's pod
through the Kubernetes API (`pods/exec`, the ClusterRole `k8up-executor` it binds to its service
account `pod-executor` in the namespace).

## Turn it on in an instance

The owner, once for K8up, then for each service (the forge: [forge.md](forge.md#turn-it-on-in-an-instance)):

1. **Cloudflare, the bucket**: dashboard > R2 Object Storage > Create bucket: a name of the
   service's own (for example `<instance>-forge-backup`), location *Automatic*, storage class
   *Standard*. Note its S3 API URL (the bucket's *Settings* > *S3 API*:
   `https://<account-id>.r2.cloudflarestorage.com/<bucket>`).
2. **Cloudflare, the token**: R2 Object Storage > *Manage API tokens* > *Create Account API
   token*: permission **Object Read & Write**, *Apply to specific buckets only*: that bucket alone;
   TTL as long as accepted (renewing it means typing it again). Copy the *Access Key ID* and the
   *Secret Access Key* (shown once).
3. **The secrets**: the service's command (`technocomplex forge-secrets` for the forge) asks for the
   bucket's S3 API URL and the token, generates the restic password, and writes the five keys;
   copy them into the password manager (`--show`).
4. **The platform store's** `conditions` (instance values of `secret-stores`) list the service's
   namespace (the forge's is listed already).
5. **Turn on** K8up and the service's backup, in one pull request of the infra repository:
   `applications.k8up.enabled=true` and `applications.<name>.backup=true` on the root application
   (the app of apps refuses a backup without K8up). K8up comes first (wave -10, its CRDs);
   factory-monitoring then renders K8up's scrape and alerts.
6. **Check**: a backup now (below), then the service's restore, tried once ([restore](#restore));
   `K8upBackupMissing` clears after the first backup.

## Alerts

From the operator's own metrics, which `factory-monitoring` scrapes from its pod (VMPodScrape,
`honorLabels`: the metrics name each backed-up namespace), evaluated by the factory's VMAlert, for
every declared service; the rules are unit-tested ([tests](#tests)):

| Alert | Fires when | Severity |
| --- | --- | --- |
| `K8upBackupMissing` | A namespace with a backup Schedule has had no successful backup for 36 hours (`k8up.backupMaxAgeHours` of factory-monitoring), for an hour; also when the operator stops reporting (its last known Schedules count for 7 days). A new Schedule fires it until its first backup, on purpose | critical |
| `K8upJobFailed` | The last backup, check or prune of a Schedule failed after its retries (two, `BACKUP_GLOBAL_BACKOFF_LIMIT`), until the next one of the same type succeeds | warning |

K8up counts a Backup started by hand with its Schedule when it carries the Schedule's label
(`backup-now.sh` sets it). The operator keeps these figures in memory: a restart forgets a failed
job (the next one sets it again) but not the history the alert reads, which stays in
VictoriaMetrics.

## A backup now

```sh
technocomplex shell /run/technocomplex/ai-factory/scripts/backup/backup-now.sh <namespace> <name> [--tag TAG]...
```

It creates a K8up `Backup` from the service's Schedule (its repository, PodConfig and settings,
not its timing), tagged with the service's name, `manual` or the `--tag`s given, and the Backup's
own name; waits until it ends; and prints, last, `snapshot <id> <date> <path>`: the ID a restore
takes (the one snapshot K8up lists after the Backup and not before; if another backup of the
service ended meanwhile, it says so, and `restic snapshots --tag <Backup name>` tells them apart). The prune never
forgets such a snapshot: `restic forget <id>` by hand, once it is no longer needed. Without the
script, the same Backup by hand (the forge's):

```sh
kubectl -n forgejo get schedules.k8up.io forgejo -o yaml | yq '{"apiVersion": "k8up.io/v1", "kind": "Backup",
  "metadata": {"name": "forgejo-manual-1", "labels": {"k8up.io/schedule-name": "forgejo"}},
  "spec": (.spec.backup | del(.schedule) | .tags = ["forgejo", "manual"]) + {"backend": .spec.backend, "podConfigRef": .spec.podConfigRef}}' \
  | kubectl -n forgejo create -f -
kubectl -n forgejo get backups.k8up.io forgejo-manual-1 -w
```

The snapshots: `kubectl -n <namespace> get snapshots.k8up.io` (K8up lists them after each backup
and prune), or `restic snapshots` with the values of the Secret `k8up-repo`.

**Before an upgrade**: `backup-now.sh forgejo forgejo --tag pre-upgrade --tag forgejo-<version>`;
the prune keeps that snapshot, and a rollback restores its ID ([forge.md](forge.md#restore)).

## Restore

Every restore starts the same way, then follows the service's own procedure, documented with its
declaration and tried once when its backups are turned on:

1. **The snapshot, on the owner's machine**:
   `technocomplex shell /run/technocomplex/ai-factory/scripts/backup/snapshot-fetch.sh <namespace> <name> <snapshot ID or latest> <file>`
   starts a helper pod in the service's namespace (restic's image, `restricted`, the Secret
   `k8up-repo` in its environment, nothing mounted), streams `restic dump` of the snapshot to the
   file, writes its `.sha256` and deletes the pod. What a backup command printed comes back as that
   file (the forge's dump); a backed-up volume, as a tar (`--path` picks one of several);
2. **The service's own steps**: stop it, put the data back, start it, check. The forge's:
   [forge.md](forge.md#restore).

## Size and R2's free tier

R2's free tier is 10 GB-month of storage, then paid per GB-month, with a monthly allowance of
operations that a nightly backup stays far below; egress is free
([R2 pricing](https://developers.cloudflare.com/r2/pricing/)). What a service uses is the size of
its restic repository, compressed and deduplicated: `restic stats --mode raw-data` with the values
of `k8up-repo`, or the bucket's size in Cloudflare. With the retention of 7 daily and 4 weekly
snapshots, the repository holds one full copy plus what changed over about a month. The forge's
estimate: [forge.md](forge.md#size).

## Turn it off

Turn the services' backups off first (`applications.<name>.backup=false`: their Schedules go, their
snapshots stay in R2), then `applications.k8up.enabled=false`. The `k8up` Application keeps what it
deployed (no `pruneOnDisable`: deleting its CRDs would delete every Schedule, and it is a foundation
like KEDA); the owner deletes it by hand once no Schedule is left:

```sh
kubectl delete deployment,service,serviceaccount -n k8up -l app.kubernetes.io/name=k8up
kubectl get crd -o name | grep '\.k8up\.io$' | xargs kubectl delete    # every K8up resource with them
kubectl get clusterrole,clusterrolebinding -o name | grep -i k8up | xargs kubectl delete
# What the operator created in each backed-up namespace:
kubectl -n <namespace> delete serviceaccount pod-executor
kubectl -n <namespace> delete rolebinding pod-executor-namespaced
```

## Tests

On pull requests, the `backup` workflow (nothing runs on a cluster: the owner's decision,
2026-12-17 and 2026-12-28):

- [`test/backup/check.sh`](../test/backup/check.sh): the `k8up` Application (off by default, kept
  when turned off, its namespace `restricted`), its chart rendered with the factory's values and
  validated, the operator and the chart's cleanup Job at Pod Security `restricted` (Kyverno CLI);
  off by default changes nothing (no Application, no backup source or declaration, no scrape or
  alert without K8up's CRDs); `backup: true` adds the declaration and charts/backup, and is refused
  without K8up; the forge's declaration: Forgejo's pod carries the backup command in a container it
  has, selected by the Schedule, and nothing of it without the backup on; the Schedule, PodConfig
  and ExternalSecret agree with K8up's settings and with the keys `technocomplex forge-secrets`
  writes; the pod K8up builds from the PodConfig passes `restricted`, and fails it without the
  PodConfig's settings; the alerts' unit tests with vmalert-tool
  ([`test/backup/k8up-alerts.test.yaml`](../test/backup/k8up-alerts.test.yaml): daily backups, a
  new Schedule, backups that stop, an operator that goes silent or restarts, deleted Schedules,
  failed jobs), which fail on a broken rule; `backup-now.sh` and `snapshot-fetch.sh` against a stub
  of kubectl, and `snapshot-fetch.sh`'s pod at `restricted`. K8up's resources are validated against
  the CRDs of the pinned chart, the schema catalog lagging behind;
- [`test/backup/forgejo-dump.sh`](../test/backup/forgejo-dump.sh), for the forge's Forgejo and for
  the LTS release (15) an instance may still run: a Forgejo with content (an account, an
  organization, a repository with a branch, a pull request, an issue, a package, two runners), its
  backup command as K8up runs it (a whole tar on stdout), then the forge's restore steps:
  `forge-volume.sh from-dump` refuses a dump cut short and lays the dump out as the volume's tar, a
  second Forgejo starts on it and holds the same repositories, branches, pull requests, issues,
  accounts, runners and package (its file included).

On the cluster, each service's restore, tried once when its backups are turned on (the forge's:
[forge.md](forge.md#try-it-once)), is the real check, with the alerts afterwards.
