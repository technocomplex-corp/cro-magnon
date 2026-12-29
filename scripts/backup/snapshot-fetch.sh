#!/usr/bin/env bash
# Fetches a snapshot of a service's K8up backup to the owner's machine, the first step of every
# restore (docs/backup.md#restore): what a backup command printed (the forge: its forgejo dump),
# or a backed-up volume as a tar. It starts a helper pod in the service's namespace (restic's image,
# Pod Security `restricted`, the repository Secret `k8up-repo` in its environment, nothing mounted)
# and streams `restic dump` of the snapshot to FILE, then writes FILE.sha256. It changes the
# cluster only by that pod, deleted at the end; it reads the repository, never writes to it.
#
# Usage: snapshot-fetch.sh NAMESPACE SERVICE SNAPSHOT FILE [--path PATH] [--dry-run]
#
#   NAMESPACE, SERVICE  the service (the forge: forgejo forgejo)
#   SNAPSHOT            a snapshot ID (backup-now.sh prints it; kubectl -n NAMESPACE get
#                       snapshots.k8up.io lists them), or `latest`: the newest of the service
#   FILE                a new file on this machine
#   --path PATH         the path inside the snapshot (default: its only path)
#   --dry-run           prints the helper pod and changes nothing
#
# The file is kept only with the SHA-256 of what restic stored (computed in the helper pod first):
# a stream cut short or changed is fetched again (three tries), then refused.
#
# Run it from the owner's machine, with kubectl and yq, for example in the toolbox:
#   technocomplex shell /run/technocomplex/ai-factory/scripts/backup/snapshot-fetch.sh forgejo forgejo latest forgejo-dump.tar
# (`technocomplex shell` mounts the current directory, where FILE goes.) Environment:
# TECHNOCOMPLEX_CONTEXT (the kubeconfig context; empty: the current one), RESTIC_IMAGE.
set -euo pipefail
shopt -s inherit_errexit

context=${TECHNOCOMPLEX_CONTEXT:-}
image=${RESTIC_IMAGE:-docker.io/restic/restic:0.20.0}
secret=k8up-repo
pod='snapshot-fetch'
fail() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '9p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
k() { kubectl ${context:+--context "$context"} "$@"; }

args=() path='' dry_run=''
while [ "$#" -gt 0 ]; do
  case $1 in
    --path) if [ "$#" -lt 2 ] || [ -z "$2" ]; then fail "--path needs a value"; fi; path=$2; shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    -*) usage ;;
    *) args+=("$1"); shift ;;
  esac
done
[ "${#args[@]}" = 4 ] || usage
namespace=${args[0]} service=${args[1]} snapshot=${args[2]} file=${args[3]}
[[ $snapshot == latest || $snapshot =~ ^[0-9a-f]{8,64}$ ]] || fail "SNAPSHOT: a snapshot ID or latest"
[[ $service =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || fail "SERVICE: the service's name"
[ ! -e "$file" ] || fail "$file exists: give a new file"
[ -d "$(dirname "$file")" ] || fail "no directory $(dirname "$file")"

manifest() {
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: $namespace
  labels:
    app.kubernetes.io/name: snapshot-fetch
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  enableServiceLinks: false
  terminationGracePeriodSeconds: 5
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: restic
      image: $image
      command: [sleep, "86400"]
      envFrom:
        - secretRef:
            name: $secret
      env:
        - name: AWS_DEFAULT_REGION
          value: auto
        - name: HOME
          value: /tmp
        - name: RESTIC_CACHE_DIR
          value: /tmp/cache
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: [ALL]
      resources:
        requests:
          cpu: 50m
          memory: 128Mi
        limits:
          memory: 1Gi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir:
        sizeLimit: 2Gi
EOF
}

if [ -n "$dry_run" ]; then
  echo "Would start this pod, stream snapshot $snapshot of $namespace/$service to $file, write $file.sha256:"
  manifest
  exit 0
fi
k -n "$namespace" get secret "$secret" -o name >/dev/null || fail "no Secret $namespace/$secret: is the service's backup on?"

trap 'k -n "$namespace" delete pod "$pod" --ignore-not-found --wait=false >/dev/null 2>&1 || true; rm -f "$file.partial"' EXIT
k -n "$namespace" delete pod "$pod" --ignore-not-found --wait=true >/dev/null
manifest | k apply -f - >/dev/null
k -n "$namespace" wait --for=condition=Ready "pod/$pod" --timeout=300s >/dev/null \
  || fail "the helper pod did not start: kubectl -n $namespace describe pod $pod"
# K8up's repository, s3:<endpoint>/<bucket>, as its operator builds it from the same Secret.
restic() { # ARGS...: restic in the helper pod
  # shellcheck disable=SC2016 # expanded by the helper pod's shell
  k -n "$namespace" exec "$pod" -- sh -c 'RESTIC_REPOSITORY="s3:${S3_ENDPOINT%/}/${S3_BUCKET}" exec restic "$@"' restic "$@"
}

if [ "$snapshot" = latest ]; then
  listed=$(restic snapshots --json --host "$namespace" --tag "$service" latest)
else
  listed=$(restic snapshots --json "$snapshot")
fi
[ "$(yq -p json 'length' <<<"$listed")" = 1 ] || fail "snapshot $snapshot of $namespace/$service: none, or more than one: $listed"
id=$(yq -p json '.[0].id' <<<"$listed")
if [ -z "$path" ]; then
  [ "$(yq -p json '.[0].paths | length' <<<"$listed")" = 1 ] \
    || fail "snapshot $id holds several paths ($(yq -p json '.[0].paths | join(" ")' <<<"$listed")): give --path"
  path=$(yq -p json '.[0].paths[0]' <<<"$listed")
fi
# The SHA-256 of what `restic dump` gives, computed in the helper pod: the stream through
# kubectl exec may end early, without an error or with one, so the file is kept only when it has
# the same checksum (a file of a backup command, or the tar of a backed-up directory, which
# restic dump writes the same every time).
# shellcheck disable=SC2016 # expanded by the helper pod's shell
# (The image's busybox sh may lack pipefail: a failed restic is told by a mark in /tmp.)
want=$(k -n "$namespace" exec "$pod" -- sh -c 'rm -f /tmp/dump-failed
  { RESTIC_REPOSITORY="s3:${S3_ENDPOINT%/}/${S3_BUCKET}" restic dump "$@" || touch /tmp/dump-failed; } | sha256sum
  [ ! -e /tmp/dump-failed ]' restic "$id" "$path") || fail "restic dump of $path in snapshot $id failed in the helper pod (its error above)"
want=${want%% *}
[[ $want =~ ^[0-9a-f]{64}$ ]] || fail "no checksum of $path in snapshot $id from the helper pod"
echo "Fetching $path of snapshot $id ($(yq -p json '.[0].time' <<<"$listed"), tags $(yq -p json '.[0].tags // [] | join(",")' <<<"$listed")) to $file..."
for attempt in 1 2 3; do
  status=0
  restic dump "$id" "$path" > "$file.partial" || status=$?
  got=$(sha256sum < "$file.partial")
  [ "${got%% *}" != "$want" ] || break
  echo "Attempt $attempt: $(wc -c < "$file.partial" | tr -d ' ') bytes received (kubectl exit $status), not what restic stored: the stream was cut or changed." >&2
  [ "$attempt" -lt 3 ] || fail "snapshot $id: three fetches differ from what restic stored (SHA-256 $want): $file not written"
done
mv "$file.partial" "$file"
(cd "$(dirname "$file")" && sha256sum "$(basename "$file")") > "$file.sha256"
echo "Done: $file ($(du -h "$file" | cut -f1)) and $file.sha256."
