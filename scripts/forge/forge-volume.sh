#!/usr/bin/env bash
# A cold copy of Forgejo's volume, for an upgrade that cannot be undone (docs/forge.md#upgrade):
# Forgejo stopped, the whole volume `forgejo-data` (repositories, SQLite database, LFS, packages,
# app.ini) streamed as a tar to the owner's machine, and put back as it was if the upgrade fails.
# Unlike `forgejo dump`, it needs no import: the copy is the volume of the old version (contents,
# modes and links; every file owned by Forgejo's UID), and the old version starts on it as before.
#
# Usage: forge-volume.sh stop    [--dry-run]
#        forge-volume.sh backup  FILE [--dry-run]
#        forge-volume.sh from-dump DUMP FILE
#        forge-volume.sh restore FILE --confirm [--dry-run]
#        forge-volume.sh start   [--dry-run]
#        forge-volume.sh manifest (backup | restore)
#
#   stop      turns off the automatic sync of Argo CD's `root` and `forgejo` Applications (so that
#             Argo CD does not start Forgejo again), keeping root's own policy in an annotation,
#             scales the Deployment `forgejo` to 0 and waits until its pod is gone;
#   backup    refuses unless Forgejo is stopped and no other pod mounts the volume; starts a helper pod that mounts the volume
#             read-only, streams it to FILE (a new file), checks that the tar holds as many entries
#             as the volume, and writes FILE.sha256;
#   from-dump lays a forgejo dump (the forge's K8up backup, fetched with
#             scripts/backup/snapshot-fetch.sh) out as the volume's content, on this machine, with
#             scripts/forge/restore_layout.py (the database rebuilt from its SQL export), into FILE
#             (a new tar, as `backup` writes) and FILE.sha256, for `restore`; it reads nothing of
#             the cluster and changes nothing there (docs/forge.md#restore);
#   restore   refuses unless Forgejo is stopped, no other pod mounts the volume, --confirm is given
#             and FILE matches FILE.sha256;
#             starts a helper pod that mounts the volume, EMPTIES IT, extracts FILE into it and
#             checks the number of entries;
#   start     puts back the automatic sync policy `stop` kept for `root`: the root application turns
#             the sync of `forgejo` back on, which starts Forgejo at the version of the instance's
#             pin. Applying the instance's root application (`kubectl apply -k <infra>/bootstrap`,
#             as a pin change does) turns it back on as well;
#   manifest  prints the helper pod (the tests check it against the forge's policies).
#
# --dry-run says what would be done and changes nothing (it reads the cluster, except for
# `manifest`). The helper pod runs Forgejo's image (values/forgejo/values.yaml, any image with a
# POSIX tar would do), as UID 1000 under Pod Security `restricted`, and is deleted at the end.
#
# Run it from the owner's machine, with kubectl and yq (and python3 for `from-dump`), for example in
# the toolbox:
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
# Where `stop` keeps the automatic sync policy of the root application, for `start`.
kept=technocomplex.io/forge-volume-automated

fail() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '8,13p' "$0" | sed 's/^# \{0,1\}//' >&2; exit "${1:-2}"; }
k() { kubectl ${context:+--context "$context"} "$@"; }

helper_image() {
  if [ -n "${FORGE_HELPER_IMAGE:-}" ]; then
    printf '%s\n' "$FORGE_HELPER_IMAGE"
    return
  fi
  echo "code.forgejo.org/forgejo/forgejo:$(yq '.image.tag' "$root/values/forgejo/values.yaml")"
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
    -h | --help) usage 0 ;;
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
    [ -z "$(automated "$app")" ] \
      || fail "the automatic sync of the Application $app is on: run \`$0 stop\` first"
  done
  # Another pod on the volume (a forgotten helper, a K8up job of a volume backup) would read it
  # while it is emptied, or write to it during the copy.
  local others
  others=$(k --namespace "$namespace" get pods -o json | CLAIM=$claim POD=$pod yq -p json -oy '.items[]
    | select(.metadata.name != strenv(POD) and (.status.phase == "Pending" or .status.phase == "Running"))
    | select([.spec.volumes[]? | .persistentVolumeClaim.claimName] | any_c(. == strenv(CLAIM)))
    | .metadata.name')
  [ -z "$others" ] || fail "other pods mount the volume $claim: $(echo "$others" | xargs); wait until they end"
}

automated() {
  k --namespace argocd get applications.argoproj.io "$1" -o jsonpath='{.spec.syncPolicy.automated}'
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
    # The root application first: with selfHeal, it would turn the sync of forgejo back on. Its
    # policy is kept for `start` (not overwritten when `stop` runs twice); forgejo's comes back
    # from root, which renders it.
    policy=$(automated root)
    patch=$(POLICY=$policy KEPT=$kept yq -n -o json -I 0 '.spec.syncPolicy.automated = null
      | with(select(strenv(POLICY) != ""); .metadata.annotations[strenv(KEPT)] = strenv(POLICY))')
    run k --namespace argocd patch applications.argoproj.io root --type merge --patch "$patch"
    run k --namespace argocd patch applications.argoproj.io forgejo --type merge \
      --patch '{"spec":{"syncPolicy":{"automated":null}}}'
    run k --namespace "$namespace" scale deployment forgejo --replicas 0
    if [ "$dry_run" = 0 ]; then
      k --namespace "$namespace" wait --for=delete pod --selector "$selector" --timeout=300s >/dev/null 2>&1 || true
      [ -z "$(forgejo_pods)" ] || fail "a pod of Forgejo is still there after 5 minutes"
      echo "Forgejo is stopped, and Argo CD will not start it again until \`$0 start\`."
    fi ;;

  start)
    [ "$#" = 0 ] || usage
    policy=$(k --namespace argocd get applications.argoproj.io root -o json \
      | KEPT=$kept yq -p json -oy '.metadata.annotations[strenv(KEPT)] // ""')
    if [ -n "$(automated root)" ]; then
      # Turned on already, by applying the instance's root application (a pin change).
      [ -z "$policy" ] || run k --namespace argocd patch applications.argoproj.io root --type merge \
        --patch "$(KEPT=$kept yq -n -o json -I 0 '.metadata.annotations[strenv(KEPT)] = null')"
      echo "The automatic sync of root is already on."
      exit 0
    fi
    if [ -z "$policy" ]; then
      # bootstrap/root-app.yaml's policy, when `stop` kept none.
      policy='{"prune":true,"selfHeal":true}'
      echo "warning: no policy kept by \`$0 stop\` on root; using $policy" >&2
    fi
    patch=$(POLICY=$policy KEPT=$kept yq -n -o json -I 0 '.spec.syncPolicy.automated = (strenv(POLICY) | from_json)
      | .metadata.annotations[strenv(KEPT)] = null')
    run k --namespace argocd patch applications.argoproj.io root --type merge --patch "$patch"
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

  from-dump)
    [ "$#" = 2 ] || usage
    dump=$1 file=$2
    [ -f "$dump" ] || fail "no dump $dump"
    [ ! -e "$file" ] || fail "$file exists: give a new file"
    [ -d "$(dirname "$file")" ] || fail "no directory $(dirname "$file")"
    if [ "$dry_run" = 1 ]; then
      echo "would lay $dump out as the volume's content, then write $file and $file.sha256"
      exit 0
    fi
    layout=$(mktemp -d "$(dirname "$file")/.forge-volume.XXXXXX")
    trap 'rm -rf "$layout" "$file.partial"' EXIT
    mkdir "$layout/data"
    python3 "$root/scripts/forge/restore_layout.py" "$dump" "$layout/data" \
      || fail "$dump does not lay out (above): nothing was written"
    # The same tar as `backup` writes: the volume's top-level entries, no ./ prefix.
    (cd "$layout/data" && set -- && for e in * .[!.]* ..?*; do
      if [ -e "$e" ] || [ -L "$e" ]; then set -- "$@" "$e"; fi
    done && exec tar -cf - "$@") > "$file.partial"
    mv "$file.partial" "$file"
    (cd "$(dirname "$file")" && sha256sum "$(basename "$file")") > "$file.sha256"
    echo "Done: $file ($(du -h "$file" | cut -f1), $(tar -tf "$file" | wc -l | tr -d ' ') entries) and $file.sha256:"
    echo "the volume's content from $dump. Then \`$0 stop\`, \`$0 restore $file --confirm\`, \`$0 start\`." ;;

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
    # umask 0: the modes of the copy, not the helper's umask (as UID 1000, tar cannot restore owners).
    k --namespace "$namespace" exec -i "$pod" -- sh -c 'umask 0 && exec tar -C /data -xf -' < "$file"
    got=$(volume_entries)
    [ "$got" = "$expected" ] || fail "the volume holds $got entries, $file $expected: the restore is incomplete"
    echo "Done: the volume $claim holds $file again. Pin the Forgejo version it was taken with, then \`$0 start\`." ;;

  *) usage ;;
esac
