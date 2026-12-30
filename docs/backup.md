# Backups

The factory's backup tool is [K8up](https://k8up.io/) (Apache-2.0), an operator built on
[restic](https://restic.net/). Every service that keeps data declares its backup the same way, in
one file of its own, versioned in Git and deployed by Argo CD, to **its own Cloudflare R2 bucket**
with **its own token** limited to that bucket. The forge is the first service declared this way,
and nothing in the factory treats it differently ([forge.md](forge.md#backup)); Dev's home is the
second ([dev.md](dev.md#backup)).

Decided by the owner on 2026-12-28: scenario B of transformation 002 (one standard tool for every
backup to R2, instead of a home-made backup per service); scenarios A (keep the home-made backup)
and C (Velero) were set aside. It replaces the forge's home-made `forge-backup` chart; and no
monthly restore test (owner, 2026-12-28): each service's restore is documented and tried once when
its backups are turned on.

| Part | Where | What it does |
| --- | --- | --- |
| `k8up` Application | K8up's official chart (`k8up-io/k8up`), [`values/k8up/values.yaml`](../values/k8up/values.yaml); namespace `k8up` (`restricted`), wave -10 | The operator and its CRDs; off by default |
| A service's declaration | `values/<name>/backup.yaml`, turned on with `applications.<name>.backup: true` | Its consistent copy (if it needs one) and its backup settings |
| [`charts/backup`](../charts/backup/) | One more source of the service's Application | Its K8up `Schedule` (backup, check, prune), the `PodConfig` of its jobs, its repository's ExternalSecret; when it names its version, its [copy before an upgrade](#the-copy-before-an-upgrade) (a PreSync hook) |
| Common alerts | [`charts/factory-monitoring`](../charts/factory-monitoring/templates/k8up.yaml), rendered only where K8up's CRDs exist | K8up's metrics scraped; `K8upBackupMissing`, `K8upJobFailed`, `PreUpgradeCopyFailed` for every declared service |
| Scripts | [`scripts/backup/`](../scripts/backup/) | `backup-now.sh` (a backup now), `snapshot-fetch.sh` (a snapshot to the owner's machine, the first step of a restore), `rollback.sh` ([`technocomplex rollback`](#rollback)), `sync-hold.sh` (Argo CD's automatic sync [held](#automatic-sync-held)) |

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
    (below); without, the instance creates that Secret itself;
  - with `preUpgrade.versionKeys` (the keys of its values that hold its version), its **copy
    before an upgrade** ([below](#the-copy-before-an-upgrade)); to read them, charts/backup takes
    the service's own values first, in the order its chart reads them (`values.yaml`, `sso.yaml`,
    then the declaration, then the instance's `<name>/values.yaml`), and the version of its chart
    as `chartVersion`;
- **`technocomplex rollback`** reads its `backup.restore.script`: the script, in this repository,
  that puts a snapshot back ([rollback](#rollback)).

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
  preUpgrade:               # its copy before an upgrade: a change of Forgejo's image tag
    versionKeys: [image.tag]
  restore:                  # technocomplex rollback
    script: scripts/forge/restore-snapshot.sh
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
| `K8upBackupMissing` | A namespace with a backup Schedule has had no successful backup for 36 hours (`k8up.backupMaxAgeHours` of factory-monitoring), for an hour; also when the operator stops reporting (its last known Schedules count for 7 days). A new Schedule fires it until its first backup, on purpose. A Backup that K8up ends `nothing to backup` ([below](#nothing-to-back-up)) does not count as a success | critical |
| `K8upJobFailed` | The last backup, check or prune of a Schedule failed after its retries (two, `BACKUP_GLOBAL_BACKOFF_LIMIT`), until the next one of the same type succeeds | warning |
| `PreUpgradeCopyFailed` | The [copy before an upgrade](#the-copy-before-an-upgrade) of a service failed (its hook Job, from kube-state-metrics), so its upgrade was not applied; until a sync of the service replaces the failed Job | critical |

K8up counts a Backup started by hand with its Schedule when it carries the Schedule's label
(`backup-now.sh` sets it). The operator keeps these figures in memory: a restart forgets a failed
job (the next one sets it again) but not the history the alert reads, which stays in
VictoriaMetrics.

## A backup now

```sh
technocomplex shell /run/technocomplex/ai-factory/scripts/backup/backup-now.sh <namespace> <name> [--tag TAG]...
```

It first waits (`--pod-wait`, 5 minutes by default) for something to back up, and fails without
creating anything if there is none ([nothing to back up](#nothing-to-back-up)). It creates a K8up `Backup` from the service's Schedule (its repository, PodConfig and settings,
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

If the Backup fails, it prints the last lines of its job pods, caught while they ran: K8up's job
retries in the same pod, and Kubernetes deletes the pod, with its logs, once the Job gives up (for
example restic refused by the bucket: `client.BucketExists: Unauthorized`, a token the bucket does
not accept).

The snapshots: `kubectl -n <namespace> get snapshots.k8up.io` (K8up lists them after each backup
and prune), or `restic snapshots` with the values of the Secret `k8up-repo`.

**Before an upgrade**, nothing to do by hand: the [copy before an upgrade](#the-copy-before-an-upgrade)
takes it.

## The copy before an upgrade

An upgrade that cannot be undone (a Forgejo major migrates its database at its first start) needs
a copy of the data taken just before; for the owner it stays a merge. A service opts in with one
line of its declaration, `backup.preUpgrade.versionKeys`: the keys of its values whose values make
its version (the forge: `image.tag`; `chartVersion` for a service whose chart is its version).
charts/backup then renders, in the service's Application:

- the ConfigMap **`<name>-data-version`**: the version of the service's data, applied by every
  sync in the earliest wave (-100), before the service's workloads, so that it names the new
  version as soon as the new version may have touched the data;
- a **PreSync hook**, the Job `<name>-pre-upgrade-copy` (Python with its standard library only, at
  Pod Security `restricted`, [`pre_upgrade.py`](../charts/backup/scripts/pre_upgrade.py)), with its
  service account and a Role limited to the service's namespace (its three ConfigMaps, the
  Schedule, Backups and Snapshots of K8up). Argo CD runs it at every sync of the Application,
  before anything else of the sync (hook weight -100, before a chart's own migration hook):
  - the version being applied **equals** `<name>-data-version`, or there is no record yet (the
    first sync with it): it ends at once, **no copy**. A sync without a version change (another
    value, a release that does not change the service, a self-heal) takes a few seconds more,
    the time of the hook's pod;
  - **they differ**: an upgrade. It waits for a Backup of the service still running (the
    nightly one: its snapshot could not be told apart from the copy's), then creates a K8up
    Backup from the service's Schedule, as
    `backup-now.sh` does (its repository, PodConfig and label, so that the alerts count it),
    tagged `pre-upgrade`, `<name>-<old version>` and `upgrade-to-<new version>` (never
    `scheduled`: the prune keeps it until it is forgotten by hand), waits for it (up to
    `backup.activeDeadlineSeconds`), and records it in the ConfigMap **`<name>-pre-upgrade`**:
    the old and new versions, the snapshot's ID and date, the Backup and when it was taken,
    which the [rollback](#rollback) reads. Then the sync goes on and applies the new version;
  - **the copy fails** (nothing to back up within `backup.preUpgrade.podWaitSeconds`, 5 minutes, the Backup
    fails, does not end or ends `nothing to backup`, no Schedule, no new snapshot, or one without a
    path): the hook fails, so **the sync fails before anything is applied**: the
    running version keeps running on its data, and `PreUpgradeCopyFailed` fires (critical, until
    a sync of the service succeeds). Argo CD does not try the same revision again by itself: once
    the cause is fixed (often the backup itself, which `K8upJobFailed` names), sync the
    Application again (Argo CD's UI or CLI, or
    `kubectl -n argocd patch applications.argoproj.io <name> --type merge -p '{"operation":{"initiatedBy":{"username":"owner"},"sync":{}}}'`);
  - the version a [rollback](#rollback) came back from, while its mark `<name>-rollback` is
    there: refused the same way (the new version would start on the restored data).

**What the copy is**: the service's own backup, the one its Schedule takes every night, taken now
(the forge's: `forgejo dump` of the running forge, a consistent copy with no downtime). It is
what the service's restore takes ([restore](#restore)).

**Jobs running at that time**: the copy waits for a backup of the service still running, and K8up
for a check or prune, which holds the repository's exclusive lock, all within the copy's deadline;
while the copy runs, K8up starts no other backup of the Schedule (the copy carries its label). The service's own work goes on during the copy, which is taken while the
service runs; what is written between the copy and the new version's start is in neither the copy
nor the old data, and a rollback loses it. Then the new version replaces the old one, as any
rollout: the forge's CI jobs running then lose their connection to Forgejo for the restart; the
runners retry, and a job that fails is run again ([forge.md](forge.md#upgrade)).

**Argo CD's automatic sync, the instance's own included**: nothing to hold for the copy. The hook
is part of the service's Application, so whatever starts its sync (the root application after an
instance's pin moves, an instance's values change, a self-heal, a sync by hand) runs it first. The
instance's own Application, which applies the root application from the instance's `bootstrap/`
with selfHeal, only changes the root application; the root application only changes the service's
Application; neither applies the service's resources, so neither can go around the hook.

**Why this way**: a hook of the service's own Application runs before any of its resources
changes, and Argo CD stops the sync when it fails: the upgrade is blocked by construction, with no
controller of its own, nothing to run by hand, and nothing on a cluster that is not deployed from
Git. Comparing with the data's version, rather than with the last sync, is what makes "a version
change" the trigger: the record moves with the data, in the same sync. Only the service's own
values are read, so a release that changes something else takes no copy.

### Nothing to back up

K8up (2.16) marks a Backup **Succeeded** with the message `nothing to backup` when it starts no job:
no pod among those the Schedule's `labelSelectors` select is Running with a backup command
(`k8up.io/backupcommand`), and no volume among them is annotated `k8up.io/backup: "true"`. Restic
then never runs and nothing is written, though the Backup says Succeeded. It happens while the
service's pod is being replaced: a Deployment with the `Recreate` strategy (Forgejo's) has no
Running pod for a while. So `backup-now.sh` and the [copy before an
upgrade](#the-copy-before-an-upgrade) wait for such a pod (Running, not being deleted) or volume
(Bound) before they create their Backup, fail if none comes, and fail on a Backup that ends
`nothing to backup` all the same. A nightly Backup that ends that way does not count as a success:
`K8upBackupMissing` fires once the last real one is older than 36 hours. To see it:
`kubectl -n <namespace> get backups.k8up.io -o yaml | yq '.items[] | .metadata.name + ": " + (.status.conditions[] | select(.type == "Completed") | .message)'`.

## Restore

Every restore follows the service's own procedure, documented with its declaration and tried once
when its backups are turned on. Nothing large should cross the owner's link to the cluster: a long
`kubectl exec` stream may be cut (through a VPN, a dump of about 96 MB was cut after about 50 s,
every try). The forge's restore runs **inside the cluster**, next to its data: a Job that dumps
the snapshot to a scratch volume, lays it out and replaces Forgejo's volume
([forge.md](forge.md#restore)).

A copy of a snapshot on the owner's machine, for a look at it or to keep it off the cluster:
`technocomplex shell /run/technocomplex/ai-factory/scripts/backup/snapshot-fetch.sh <namespace> <name> <snapshot ID or latest> <file>`
starts a helper pod in the service's namespace (restic's image, `restricted`, the Secret
`k8up-repo` in its environment, nothing mounted), streams `restic dump` of the snapshot to the
file, checks it against the SHA-256 of `restic dump` computed in the pod (a `kubectl exec` stream
may end early, with or without an error: it fetches again, three tries, then refuses), writes its
`.sha256` and deletes the pod. What a backup command printed comes back as that file (the forge's
dump); a backed-up volume, as a tar (`--path` picks one of several). On a link that cuts long
streams it may fail three times; it never keeps a partial file.

## Rollback

When a check fails after an upgrade and the service cannot be fixed forward, the owner runs one
command, never run automatically: a restore erases what the service stored since the copy. The
forge's restore runs in the cluster and writes nothing on the owner's machine; another service's
may write in the current directory:

```sh
technocomplex rollback <name> --dry-run     # what it would do, and what would be lost
technocomplex rollback <name> --confirm
# ... revert the version in Git (below), then:
technocomplex rollback <name> --finish
```

[`scripts/backup/rollback.sh`](../scripts/backup/rollback.sh), which the command runs in the
toolbox, in order:

1. **Finds** the record `<name>-pre-upgrade` of the copy, the service's restore
   (`backup.restore.script` of its declaration) and, in the Application's history (Argo CD keeps
   the last ten deployments), the last deployment before the copy; it **refuses** without any of
   them, or when the service's data is no longer at the version the copy was taken before (a
   later upgrade). It prints the plan and **what is lost**: everything the service stored since
   the copy, with the K8up snapshots taken since then, which hold some of it. `--dry-run` stops
   here, after the restore's own dry run; without `--confirm`, it stops too;
2. **A copy of what the service holds now**: `backup-now.sh` with the tags `pre-rollback` and
   `<name>-<new version>`, so that nothing is lost for good (kept by the prune; fetch it with
   `snapshot-fetch.sh`). If it fails, nothing else is done; `--without-copy` goes on without it,
   when the new version does not even run;
3. **Argo CD's automatic sync held** ([below](#automatic-sync-held)), and the rollback marked
   (ConfigMap `<name>-rollback`): from then on the pre-upgrade hook refuses the new version. The
   mark records the step the rollback is at: if a later step fails, the command says so, leaves the
   sync held, and, run again, resumes there (the data, or the version), without a second copy;
4. **The data first**: the service's restore, with the snapshot's ID; it stops the service and
   puts the data back, without starting it (the forge's: [forge.md](forge.md#restore)). Then
   `<name>-data-version` says the old version again;
5. **The version after**: one sync of the service's Application to the revisions and sources of
   its deployment before the upgrade (Argo CD's rollback, hooks included: the hook sees no version
   change), which starts the previous version on the restored data. The command waits for it.

Then the owner checks the service (the forge's checks: [forge.md](forge.md#upgrade)), **reverts
the version in Git** ([the instance's pin](#the-instances-pin-after-a-rollback)), and runs
`--finish`, which gives the automatic sync back. The rollback's mark stays: if Git still held the
new version, the hook would refuse it and the old version would keep running (`PreUpgradeCopyFailed`
says so); an upgrade to another version removes it; to upgrade to the same version again on
purpose, delete it first (`kubectl -n <namespace> delete configmap <name>-rollback`).

### Automatic sync held

Three Applications would undo a rollback: the service's (it would sync the new version again, as
Git says), the root application (it renders the service's Application, automatic sync included),
and the **instance's own Application** (for example its `instance-root`, which syncs the
instance's `bootstrap/` from its main branch, read through the GitHub mirror, with selfHeal: it
would turn the root application's automatic sync back on within seconds).
[`sync-hold.sh`](../scripts/backup/sync-hold.sh) finds that chain from the service up, through Argo
CD's tracking (the annotation `argocd.argoproj.io/tracking-id`, or the label
`app.kubernetes.io/instance`), and turns their automatic sync off **from the top down**, keeping
each policy in the annotation `technocomplex.io/held-automated`; it gives them back from the top
down too. `forge-volume.sh stop` and `start` use it as well. While the sync is held, nothing of
the factory is synced automatically: a merge waits for `--finish`.

### The instance's pin after a rollback

The new version came from a change of the instance repository: its pin of the factory release
(the root application's `targetRevision`, in its `bootstrap/` kustomization) moved to a release
with the new version, or its values (`<name>/values.yaml`) changed the version. While the sync is
held, Argo CD reads neither, so the order does not matter for the data; but `--finish` must come
after the revert has reached what Argo CD reads:

1. a pull request of the instance repository that **reverts** that change (`git revert` of its
   merge commit), merged: the pin back to the previous release, or the values back to the old
   version. For the forge, it is merged on the forge itself, which runs again after step 5;
2. the revert on the branch the instance's Application reads: through the GitHub push mirror,
   once the mirror has pushed (the repository's *Settings > Mirror settings* syncs it now);
3. `technocomplex rollback <name> --finish`: the instance's Application syncs its `bootstrap/` (the
   pin back), the root application renders the previous release, the service's Application holds
   the old version: no version change, no copy, nothing restarts.

An instance without its own Application applies its `bootstrap/` by hand
(`kubectl apply -k <infra>/bootstrap`, [values contract](values-contract.md#root-application-patch)),
which also turns the root application's sync back on; `--finish` then gives back the rest.

### Try it once: the end-to-end test

By hand, never in CI (owner, 2026-12-28: no end-to-end test on a cluster in pull requests), on a
test cluster or on the instance at a quiet moment, with a service whose backups are on (the forge:
a staging forge, or the live one, CI idle):

1. **A version change takes a copy, then upgrades**: the instance moves the service to a new
   version (the forge: its `image.tag` in the instance's `forgejo/values.yaml`, for example from
   the LTS release to the forge's). Argo CD's sync of the service shows the hook
   `<name>-pre-upgrade-copy` first; its log ends with `Copy taken: snapshot <id>`;
   `kubectl -n <namespace> get configmap <name>-pre-upgrade -o yaml` records it; then the new
   version runs, and `<name>-data-version` says it.
2. **A sync without a version change takes no copy**: change another value of the service, or
   sync it by hand: the hook's log says `unchanged: no copy`, and no Backup is created
   (`kubectl -n <namespace> get backups.k8up.io`).
3. **A failed copy blocks the upgrade**: make the copy impossible, for example the instance's
   `<name>/backup.yaml` with `backup.preUpgrade.timeoutSeconds: 120`, and K8up's operator stopped
   (`sync-hold.sh hold k8up`, then `kubectl -n k8up scale deployment k8up --replicas 0`); then
   change the version: the sync fails at the hook, the old version keeps running (its pod is not
   replaced), `PreUpgradeCopyFailed` fires. Give K8up back (`sync-hold.sh release k8up`), sync the
   service again: the copy is taken, the upgrade goes on; remove the timeout.
4. **The rollback**: `technocomplex rollback <name> --dry-run` (the plan, what is lost), then
   `--confirm`: the pre-rollback copy, the sync held (`kubectl -n argocd get applications.argoproj.io`
   shows no automatic sync on the chain), the data back, the old version running on it, with what
   was written before the upgrade and nothing written after; a sync by hand of the new version is
   refused by the hook. Revert the instance's change, `--finish`: every Application Synced, no copy
   taken, the old version still running.
5. Note the result in an issue of the instance repository; forget the test's snapshots by hand
   (`restic forget <id>`) if they are not needed.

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
  failed jobs, a failed pre-upgrade copy), which fail on a broken rule; `backup-now.sh` (its Backup, nothing to
  back up refused, a Backup that ends `nothing to backup` refused, a failed job's log shown) and
  `snapshot-fetch.sh` (a cut stream fetched again, then refused) against a stub of kubectl, and `snapshot-fetch.sh`'s pod at `restricted`. K8up's
  resources are validated against the CRDs of the pinned chart, the schema catalog lagging behind.
  The copy before an upgrade: charts/backup reads the service's values as its chart does; the
  forge's version (its image tag, the instance's winning) in the hook and in the record; the hook
  first among the PreSync hooks, kept until the next sync, its rights limited to the namespace,
  at `restricted`, running the tested script; nothing of it for a service that names no version;
- [`test/backup/pre_upgrade_test.py`](../test/backup/pre_upgrade_test.py): the hook against a fake
  Kubernetes API that answers for K8up: no copy without a version change or without a record, a
  copy and its record on a version change (its tags, the Schedule's settings), a running backup
  waited for and a late older snapshot ignored, a failed copy, one that never ends or leaves no
  snapshot, nothing to back up (no pod, one not Running, being deleted, unannotated or not
  selected; the pod being replaced waited for, the wait bounded; an annotated volume), a Backup that
  ends `nothing to backup`, a missing Schedule, the version a rollback came back from, names that
  fit K8up's;
- [`test/backup/rollback.sh`](../test/backup/rollback.sh): the rollback on a simulated upgrade of
  the forge, against a fake kubectl that plays the cluster, K8up and Argo CD, with the instance's
  own Application above the root application: its refusals (no pre-upgrade copy, no `--confirm`,
  the copy of another upgrade, a history that lost the deployment, a failed pre-rollback copy),
  none of which changes anything; `--dry-run` and what it says is lost; the order (the copy, the
  sync held from the top, the mark, the data put back while held, then one sync to the deployment
  before the upgrade); a second rollback refused; `--finish`; a rollback stopped by a failed
  restore or sync, resumed where it stopped; the chain of `sync-hold.sh`, and the policy a former
  `forge-volume.sh stop` kept. The
  command's own test checks that `technocomplex rollback` runs it in the current directory;
- [`test/backup/forgejo-dump.sh`](../test/backup/forgejo-dump.sh), for the forge's Forgejo and for
  the LTS release (15) an instance may still run: a Forgejo with content (an account, an
  organization, a repository with a branch, a pull request, an issue, a package, two runners), its
  backup command as K8up runs it (a whole tar on stdout), then the forge's restore steps: the
  restore Job's script (with a stub of restic) and `forge-volume.sh from-dump` refuse a dump cut
  short, the Job's script leaving the volume as it was; it replaces a volume's old content
  (`lost+found` kept) with the dump laid out, as `from-dump` lays it out, and a second Forgejo
  starts on it and holds the same repositories, branches, pull requests, issues,
  accounts, runners and package (its file included). Then a dump taken while CI creates a task
  (its steps and output in the real export, the task not): imported as is, the next task fails on
  its steps; laid out by `restore_layout.py`, the orphaned rows are gone and a new task takes an id
  above the lost one.

On the cluster, each service's restore, tried once when its backups are turned on (the forge's:
[forge.md](forge.md#try-it-once)), and the [end-to-end test](#try-it-once-the-end-to-end-test) of
the copy before an upgrade and the rollback, by hand, are the real checks, with the alerts
afterwards.
