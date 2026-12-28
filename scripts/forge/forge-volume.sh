#!/usr/bin/env bash
# A cold copy of Forgejo's volume, for an upgrade that cannot be undone (docs/forge.md#upgrade):
# Forgejo stopped, the whole volume `forgejo-data` (repositories, SQLite database, LFS, packages,
# app.ini) streamed as a tar to the owner's machine, and put back as it was if the upgrade fails.
# Unlike `forgejo dump`, it needs no import: the copy is the volume of the old version, byte for
# byte, and the old version starts on it as before.
#
# Usage: forge-volume.sh stop    [--dry-run]
#        forge-volume.sh backup  FILE [--dry-run]
#        forge-volume.sh restore FILE --confirm [--dry-run]
#        forge-volume.sh start   [--dry-run]
#        forge-volume.sh manifest (backup | restore)
#
#   stop      turns off the automatic sync of Argo CD's `root` and `forgejo` Applications (so that
#             Argo CD does not start Forgejo again), scales the Deployment `forgejo` to 0 and waits
#             until its pod is gone;
#   backup    refuses unless Forgejo is stopped; starts a helper pod that mounts the volume
#             read-only, streams it to FILE (a new file), checks that the tar holds as many entries
#             as the volume, and writes FILE.sha256;
#   restore   refuses unless Forgejo is stopped, --confirm is given and FILE matches FILE.sha256;
#             starts a helper pod that mounts the volume, EMPTIES IT, extracts FILE into it and
#             checks the number of entries;
#   start     turns the automatic sync of `root` back on: the root application turns the sync of
#             `forgejo` back on, which starts Forgejo at the version of the instance's pin;
#   manifest  prints the helper pod (the tests check it against the forge's policies).
#
# --dry-run says what would be done and changes nothing (it reads the cluster, except for
# `manifest`). The helper pod runs Forgejo's image (charts/forge-backup/values.yaml, any image with
# a POSIX tar would do), as UID 1000 under Pod Security `restricted`, and is deleted at the end.
#
# Run it from the owner's machine, with kubectl and yq, for example in the toolbox:
#   technocomplex shell /run/technocomplex/ai-factory/scripts/forge/forge-volume.sh stop
# (`technocomplex shell` mounts the current directory, where FILE goes.) Environment:
# TECHNOCOMPLEX_CONTEXT (the kubeconfig context; empty: the current one), FORGE_NAMESPACE
# (forgejo), FORGE_CLAIM (forgejo-data), FORGE_HELPER_IMAGE (the image of the helper pod).
set -euo pipefail
shopt -s inherit_errexit

root="$(cd "$(dirname "$0")/../.." && pwd)"
namespace=${FORGE_NAMESPACE:-forgejo}
claim=${FORGE_CLAIM:-forgejo-data}
context=${TECHNOCOMPLEX_CONTEXT:-}
pod=forge-volume-copy
selector=app.kubernetes.io/name=forgejo,app.kubernetes.io/instance=forgejo

fail() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '8,12p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
k() { kubectl ${context:+--context "$context"} "$@"; }

helper_image() {
  if [ -n "${FORGE_HELPER_IMAGE:-}" ]; then
    printf '%s\n' "$FORGE_HELPER_IMAGE"
    return
  fi
  yq '.forgejo.image.repository + ":" + .forgejo.image.tag' "$root/charts/forge-backup/values.yaml"
}

# The helper pod: MODE backup mounts the volume read-only, restore read-write.
manifest() {
  local read_only=true
  [ "$1" = backup ] || read_only=false
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: $namespace
  labels:
    app.kubernetes.io/name: forge-volume-copy
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  enableServiceLinks: false
  terminationGracePeriodSeconds: 5
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 1000
    fsGroup: 1000
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: copy
      image: $(helper_image)
      command: [sleep, "86400"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: [ALL]
      resources:
        requests:
          cpu: 50m
          memory: 64Mi
        limits:
          memory: 512Mi
      volumeMounts:
        - name: data
          mountPath: /data
          readOnly: $read_only
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: $claim
        readOnly: $read_only
EOF
}

dry_run=0 confirm=0 args=()
for arg in "$@"; do
  case $arg in
    --dry-run) dry_run=1 ;;
    --confirm) confirm=1 ;;
    -h | --help) usage ;;
    -*) fail "unknown option $arg" ;;
    *) args+=("$arg") ;;
  esac
done
set -- ${args[@]+"${args[@]}"}
[ "$#" -ge 1 ] || usage
command=$1
shift

# Runs a command that changes the cluster, or says it with --dry-run.
run() {
  if [ "$dry_run" = 1 ]; then
    echo "would run: $*"
  else
    "$@"
  fi
}

forgejo_pods() {
  k --namespace "$namespace" get pods --selector "$selector" -o name
}

require_stopped() {
  local replicas
  replicas=$(k --namespace "$namespace" get deployment forgejo -o jsonpath='{.spec.replicas}')
  [ "$replicas" = 0 ] || fail "the Deployment forgejo has $replicas replicas: run \`$0 stop\` first"
  [ -z "$(forgejo_pods)" ] || fail "a pod of Forgejo is still there: wait until it is gone"
  # Argo CD would start Forgejo again while the copy runs.
  for app in root forgejo; do
    [ -z "$(k --namespace argocd get applications.argoproj.io "$app" -o jsonpath='{.spec.syncPolicy.automated}')" ] \
      || fail "the automatic sync of the Application $app is on: run \`$0 stop\` first"
  done
}

start_helper() {
  k --namespace "$namespace" delete pod "$pod" --ignore-not-found --wait=true >/dev/null
  manifest "$1" | k apply -f - >/dev/null
  k --namespace "$namespace" wait --for=condition=Ready "pod/$pod" --timeout=300s >/dev/null \
    || fail "the helper pod did not start: kubectl -n $namespace describe pod $pod"
}

stop_helper() {
  k --namespace "$namespace" delete pod "$pod" --ignore-not-found --wait=false >/dev/null || true
}

in_helper() {
  k --namespace "$namespace" exec "$pod" -- "$@"
}

# Everything on the volume but lost+found, which belongs to the filesystem (root-owned on ext4),
# not to Forgejo: the copy leaves it out, the restore leaves it in place.
volume_entries() {
  in_helper sh -c 'find /data -mindepth 1 -path /data/lost+found -prune -o -print | wc -l' | tr -d ' '
}
# Shell code for the helper pod: in /data, its top-level entries but lost+found as arguments.
# shellcheck disable=SC2016 # Expanded by the helper pod's shell, not here.
top_level='cd /data && set -- && for e in * .[!.]* ..?*; do
  if [ -e "$e" ] || [ -L "$e" ]; then [ "$e" = lost+found ] || set -- "$@" "$e"; fi
done'

case $command in
  manifest)
    [ "$#" = 1 ] || usage
    case $1 in backup | restore) ;; *) usage ;; esac
    manifest "$1" ;;

  stop)
    [ "$#" = 0 ] || usage
    # The root application first: with selfHeal, it would turn the sync of forgejo back on.
    for app in root forgejo; do
      run k --namespace argocd patch applications.argoproj.io "$app" --type merge \
        --patch '{"spec":{"syncPolicy":{"automated":null}}}'
    done
    run k --namespace "$namespace" scale deployment forgejo --replicas 0
    if [ "$dry_run" = 0 ]; then
      k --namespace "$namespace" wait --for=delete pod --selector "$selector" --timeout=300s >/dev/null 2>&1 || true
      [ -z "$(forgejo_pods)" ] || fail "a pod of Forgejo is still there after 5 minutes"
      echo "Forgejo is stopped, and Argo CD will not start it again until \`$0 start\`."
    fi ;;

  start)
    [ "$#" = 0 ] || usage
    run k --namespace argocd patch applications.argoproj.io root --type merge \
      --patch '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
    if [ "$dry_run" = 0 ]; then
      echo "The root application syncs again: it turns the sync of forgejo back on, which starts Forgejo."
      echo "Follow it with: kubectl -n $namespace get pods --selector $selector --watch"
    fi ;;

  backup)
    [ "$#" = 1 ] || usage
    file=$1
    [ ! -e "$file" ] || fail "$file exists: give a new file"
    [ -d "$(dirname "$file")" ] || fail "no directory $(dirname "$file")"
    require_stopped
    if [ "$dry_run" = 1 ]; then
      echo "would start the helper pod $pod (volume $claim read-only), stream the volume to $file, check it, write $file.sha256"
      exit 0
    fi
    trap stop_helper EXIT
    start_helper backup
    expected=$(volume_entries)
    echo "Copying the volume $claim ($(in_helper du -sh /data | cut -f1), $expected entries) to $file..."
    in_helper sh -c "$top_level"'; [ "$#" -gt 0 ] || exit 1; exec tar -cf - "$@"' > "$file.partial"
    got=$(tar -tf "$file.partial" | wc -l | tr -d ' ')
    [ "$got" = "$expected" ] || fail "$file.partial holds $got entries, the volume $expected: the copy is incomplete"
    mv "$file.partial" "$file"
    (cd "$(dirname "$file")" && sha256sum "$(basename "$file")") > "$file.sha256"
    echo "Done: $file ($(du -h "$file" | cut -f1), $got entries) and $file.sha256. Keep both off the cluster." ;;

  restore)
    [ "$#" = 1 ] || usage
    file=$1
    [ -f "$file" ] || fail "no file $file"
    [ -f "$file.sha256" ] || fail "no checksum $file.sha256"
    (cd "$(dirname "$file")" && sha256sum --check --quiet "$(basename "$file").sha256") \
      || fail "$file does not match $file.sha256"
    [ "$confirm" = 1 ] || [ "$dry_run" = 1 ] \
      || fail "restore empties the volume $claim: give --confirm"
    require_stopped
    expected=$(tar -tf "$file" | wc -l | tr -d ' ')
    if [ "$dry_run" = 1 ]; then
      echo "would start the helper pod $pod (volume $claim read-write), EMPTY the volume, extract $file ($expected entries) into it, check it"
      exit 0
    fi
    trap stop_helper EXIT
    start_helper restore
    echo "Emptying the volume $claim and extracting $file ($expected entries)..."
    in_helper sh -c "$top_level"'; [ "$#" = 0 ] || exec rm -rf -- "$@"'
    k --namespace "$namespace" exec -i "$pod" -- tar -C /data -xf - < "$file"
    got=$(volume_entries)
    [ "$got" = "$expected" ] || fail "the volume holds $got entries, $file $expected: the restore is incomplete"
    echo "Done: the volume $claim holds $file again. Pin the Forgejo version it was taken with, then \`$0 start\`." ;;

  *) usage ;;
esac
