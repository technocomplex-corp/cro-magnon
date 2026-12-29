#!/usr/bin/env bash
# The forge's restore of a snapshot of its K8up backup, up to Forgejo stopped on the restored volume
# (docs/forge.md#restore), done inside the cluster: nothing large crosses the owner's link (a long
# `kubectl exec` stream through a VPN may be cut). It does not start Forgejo: `forge-volume.sh
# start` does, or `technocomplex rollback forgejo`, which declares this script as the forge's
# restore (values/forgejo/backup.yaml) and starts the version the snapshot was taken with.
#
# Usage: restore-snapshot.sh SNAPSHOT --confirm [--dry-run]
#        restore-snapshot.sh --manifest SNAPSHOT
#
#   SNAPSHOT    a snapshot ID of the forge's backup (or `latest`: the newest)
#   --confirm   needed to stop Forgejo and replace its volume: everything the forge stored since
#               the snapshot is lost
#   --dry-run   says what it would do and changes nothing
#   --manifest  prints the restore's Job (the tests check it against the forge's policies)
#
# In order: Forgejo stopped (forge-volume.sh stop: Argo CD's automatic sync held, the Deployment
# scaled to 0), the volume checked free (forge-volume.sh check), then a one-off Job `forge-restore`
# in Forgejo's namespace, at Pod Security `restricted`, as Forgejo's user, with the scripts of this
# clone in the ConfigMap `forge-restore-scripts`: restic's binary (its image) and Python (the
# pre-upgrade hook's image) run scripts/forge/restore_in_cluster.py, which dumps the snapshot to a
# scratch `emptyDir` (the Secret k8up-repo: the service's repository), lays it out with
# restore_layout.py, and only then replaces the volume's content (but lost+found) and checks it.
# This machine only sends the requests and reads the Job's log. On success the Job and its
# ConfigMap are deleted; on a failure they are kept, for their log. Run again, it starts over.
#
# Run it from the owner's machine, with kubectl and yq, for example in the toolbox. Environment:
# TECHNOCOMPLEX_CONTEXT, FORGE_NAMESPACE (forgejo), FORGE_CLAIM (forgejo-data), RESTIC_IMAGE,
# FORGE_RESTORE_SCRATCH (the scratch's size limit, 20Gi: the dump and its layout, about twice the
# forge's data), FORGE_RESTORE_TIMEOUT (seconds, 10800).
set -euo pipefail
shopt -s inherit_errexit

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
context=${TECHNOCOMPLEX_CONTEXT:-}
namespace=${FORGE_NAMESPACE:-forgejo}
claim=${FORGE_CLAIM:-forgejo-data}
restic_image=${RESTIC_IMAGE:-docker.io/restic/restic:0.20.0}
scratch=${FORGE_RESTORE_SCRATCH:-20Gi}
timeout=${FORGE_RESTORE_TIMEOUT:-10800}
job=forge-restore
scripts=forge-restore-scripts
fail() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '8,9p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
k() { kubectl ${context:+--context "$context"} "$@"; }

snapshot='' confirm=0 dry_run=0 manifest=0
for arg in "$@"; do
  case $arg in
    --confirm) confirm=1 ;;
    --dry-run) dry_run=1 ;;
    --manifest) manifest=1 ;;
    -*) usage ;;
    *) [ -z "$snapshot" ] || usage; snapshot=$arg ;;
  esac
done
[ -n "$snapshot" ] || usage
[[ $snapshot == latest || $snapshot =~ ^[0-9a-f]{8,64}$ ]] || fail "SNAPSHOT: a snapshot ID or latest"
[[ $timeout =~ ^[1-9][0-9]*$ ]] || fail "FORGE_RESTORE_TIMEOUT: seconds"
python_image=$(yq '.backup.preUpgrade.image.repository + ":" + .backup.preUpgrade.image.tag' "$root/charts/backup/values.yaml")

job_manifest() {
  cat <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: $job
  namespace: $namespace
  labels:
    app.kubernetes.io/name: $job
spec:
  # Not retried by Kubernetes: the owner runs the restore again, which starts over.
  backoffLimit: 0
  activeDeadlineSeconds: $timeout
  template:
    metadata:
      labels:
        app.kubernetes.io/name: $job
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      enableServiceLinks: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        fsGroup: 1000
        seccompProfile:
          type: RuntimeDefault
      initContainers:
        # restic's binary, for the restore's container.
        - name: restic
          image: $restic_image
          command: [cp, /usr/bin/restic, /tools/restic]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: [ALL]
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
            limits:
              memory: 64Mi
          volumeMounts:
            - name: tools
              mountPath: /tools
      containers:
        - name: restore
          image: $python_image
          command: [python3, /scripts/restore_in_cluster.py, "$snapshot"]
          envFrom:
            - secretRef:
                name: k8up-repo
          env:
            - name: SERVICE
              value: forgejo
            - name: NAMESPACE
              value: $namespace
            - name: RESTIC
              value: /tools/restic
            - name: SCRATCH
              value: /scratch
            - name: DATA
              value: /data
            - name: AWS_DEFAULT_REGION
              value: auto
            - name: HOME
              value: /tmp
            - name: RESTIC_CACHE_DIR
              value: /scratch/cache
            - name: SQLITE_TMPDIR
              value: /scratch
            - name: PYTHONDONTWRITEBYTECODE
              value: "1"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: [ALL]
          resources:
            requests:
              cpu: 100m
              memory: 256Mi
            limits:
              memory: 1Gi
          volumeMounts:
            - name: data
              mountPath: /data
            - name: scratch
              mountPath: /scratch
            - name: scripts
              mountPath: /scripts
              readOnly: true
            - name: tools
              mountPath: /tools
              readOnly: true
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: $claim
        - name: scratch
          emptyDir:
            sizeLimit: $scratch
        - name: scripts
          configMap:
            name: $scripts
            defaultMode: 0555
        - name: tools
          emptyDir:
            sizeLimit: 256Mi
        - name: tmp
          emptyDir:
            sizeLimit: 64Mi
EOF
}

if [ "$manifest" = 1 ]; then
  if [ "$confirm" = 1 ] || [ "$dry_run" = 1 ]; then usage; fi
  job_manifest
  exit 0
fi
[ "$confirm" = 1 ] || [ "$dry_run" = 1 ] \
  || fail "the restore stops Forgejo and replaces its volume, losing what the forge stored since the snapshot: give --confirm"

if [ "$dry_run" = 1 ]; then
  "$here/forge-volume.sh" stop --dry-run
  echo "would check that the volume $claim is free (forge-volume.sh check)"
  echo "would create the ConfigMap $namespace/$scripts (restore_in_cluster.py, restore_layout.py) and the Job $namespace/$job:"
  echo "  restic dump of the snapshot $snapshot to a scratch emptyDir ($scratch at most), its layout, then the volume $claim replaced"
  echo "would wait up to ${timeout}s for it, print its log, and delete both; Forgejo left stopped"
  exit 0
fi

# A restore Job still running (an earlier run whose session was cut): never deleted under it.
active=$(k -n "$namespace" get job "$job" -o jsonpath='{.status.active}' 2>/dev/null || true)
[ "${active:-0}" = 0 ] || fail "a restore Job $namespace/$job is still running (an earlier run): follow it with
kubectl -n $namespace logs -f job/$job -c restore, and run the restore again only once it has ended"
"$here/forge-volume.sh" stop
# A Job of an earlier run, ended and kept for its log, and its pod: gone before the volume is checked free.
k -n "$namespace" delete job "$job" --ignore-not-found --wait=true --cascade=foreground >/dev/null
"$here/forge-volume.sh" check
k -n "$namespace" create configmap "$scripts" \
  --from-file=restore_in_cluster.py="$here/restore_in_cluster.py" \
  --from-file=restore_layout.py="$here/restore_layout.py" \
  --dry-run=client -o yaml | k apply -f - >/dev/null
job_manifest | k create -f - >/dev/null
echo "Job $namespace/$job created: the snapshot $snapshot restored in the cluster; waiting up to ${timeout}s."

logs() { k -n "$namespace" logs "job/$job" -c restore --tail=200 2>/dev/null || echo "(no log: kubectl -n $namespace describe job $job)"; }
deadline=$((SECONDS + timeout + 60)) state='' last=$SECONDS
while [ "$SECONDS" -lt "$deadline" ]; do
  # Its counts, and its conditions: a Job whose pod was never admitted fails with no failed pod.
  state=$(k -n "$namespace" get job "$job" \
    -o jsonpath='{.status.succeeded}/{.status.failed}/{.status.conditions[?(@.status=="True")].type}' 2>/dev/null || true)
  IFS=/ read -r succeeded failed conditions <<<"$state" || true
  if [ "${succeeded:-0}" -ge 1 ] || [[ " $conditions " == *" Complete "* ]]; then state=succeeded; break; fi
  if [ "${failed:-0}" -ge 1 ] || [[ " $conditions " == *" Failed "* ]]; then state=failed; break; fi
  state=''
  if [ $((SECONDS - last)) -ge 60 ]; then
    echo "Still restoring: $(k -n "$namespace" get pods -l "job-name=$job" --no-headers 2>/dev/null | awk '{print $1, $3}' | xargs)"
    last=$SECONDS
  fi
  sleep 10
done
echo "--- The Job's log:"
logs
if [ "$state" != succeeded ]; then
  fail "the restore Job $namespace/$job ${state:-did not end}: its log above (kubectl -n $namespace logs job/$job -c restore;
kubectl -n $namespace describe job $job). Forgejo stays stopped; the volume is unchanged unless the log says it
started replacing it. Fix the cause and run the restore again; delete the Job when done:
kubectl -n $namespace delete job $job && kubectl -n $namespace delete configmap $scripts"
fi
k -n "$namespace" delete job "$job" --ignore-not-found --wait=false >/dev/null || true
k -n "$namespace" delete configmap "$scripts" --ignore-not-found >/dev/null || true
echo "Forgejo's volume holds the snapshot $snapshot; Forgejo is stopped."
