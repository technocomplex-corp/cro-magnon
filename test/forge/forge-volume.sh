#!/usr/bin/env bash
# Test of scripts/forge/forge-volume.sh (docs/forge.md#upgrade) with a stub of kubectl: the cluster
# is a few files, and `kubectl exec` runs the helper pod's command here, on a directory that stands
# for the volume. Checks the refusals (Forgejo running, Argo CD's sync on, another pod on the
# volume, no --confirm, a file that does not match its checksum), that --dry-run changes nothing,
# that a backup restores the volume as it was, lost+found left in place, and that `start` puts back
# the root application's own sync policy.
#
# Requires: bash, tar, sha256sum, yq (v4).
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
script="$root/scripts/forge/forge-volume.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "    ok: $*"; }

mkdir -p "$work/bin" "$work/state" "$work/data"
cat > "$work/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
# Stub of kubectl: state in $STUB_STATE (replicas, pods, pods.json, sync-<app>, kept-root), every
# call logged to $STUB_STATE/log; `exec` runs the command with /data replaced by $STUB_DATA.
set -euo pipefail
args=()
while [ "$#" -gt 0 ]; do
  case $1 in
    --context | --namespace | -n) shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
set -- "${args[@]}"
echo "$*" >> "$STUB_STATE/log"
case $1 in
  get)
    case "$2 $3" in
      "deployment forgejo") cat "$STUB_STATE/replicas" ;;
      "pods --selector") cat "$STUB_STATE/pods" ;;
      "job forge-restore")
        case $5 in
          *.status.active*) cat "$STUB_STATE/job-active" 2> /dev/null || true ;;
          *) cat "$STUB_STATE/job-state" 2> /dev/null || true ;;
        esac ;;
      "pods -l") echo "forge-restore-x Running" ;;
      "pods -o") cat "$STUB_STATE/pods.json" ;;
      "applications.argoproj.io "*)
        case $5 in
          # forgejo is rendered by root (Argo CD's tracking annotation); root by nothing.
          json) KEPT="$(cat "$STUB_STATE/kept-$3" 2> /dev/null)" SYNC="$(cat "$STUB_STATE/sync-$3")" APP=$3 yq -n -o json \
            '.metadata.name = strenv(APP) | .metadata.annotations."technocomplex.io/held-automated" = strenv(KEPT)
            | .spec.syncPolicy.automated = (strenv(SYNC) | select(. != "") | from_json)
            | with(select(strenv(APP) == "forgejo"); .metadata.annotations."argocd.argoproj.io/tracking-id" = "root:argoproj.io/Application:argocd/forgejo")
            | del(.. | select(. == ""))' ;;
          *) cat "$STUB_STATE/sync-$3" ;;
        esac ;;
      *) echo "stub: unexpected get $*" >&2; exit 1 ;;
    esac ;;
  patch)
    patch=$7
    if [ "$(yq -p json '.spec.syncPolicy | has("automated")' <<< "$patch")" = true ]; then
      yq -p json -o json -I 0 '.spec.syncPolicy.automated // ""' <<< "$patch" | sed 's/^""$//' > "$STUB_STATE/sync-$3"
    fi
    if [ "$(yq -p json '.metadata.annotations // {} | has("technocomplex.io/held-automated")' <<< "$patch")" = true ]; then
      yq -p json '.metadata.annotations."technocomplex.io/held-automated" // ""' <<< "$patch" > "$STUB_STATE/kept-$3"
    fi ;;
  scale) echo 0 > "$STUB_STATE/replicas"; : > "$STUB_STATE/pods" ;;
  apply) cat > "$STUB_STATE/applied.yaml" ;;
  create)
    case $2 in
      configmap) echo "configmap $3 $*" > "$STUB_STATE/configmap" ;;
      -f) cat > "$STUB_STATE/job.yaml" ;;
      *) echo "stub: unexpected $*" >&2; exit 1 ;;
    esac ;;
  logs) cat "$STUB_STATE/job-log" 2> /dev/null || echo "Done: the volume holds the snapshot." ;;
  delete | wait) ;;
  exec)
    shift
    [ "$1" != -i ] || shift
    shift 2 # the pod and --
    cmd=()
    for arg in "$@"; do cmd+=("${arg//\/data/$STUB_DATA}"); done
    "${cmd[@]}" ;;
  *) echo "stub: unexpected $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$work/bin/kubectl"
export PATH="$work/bin:$PATH" STUB_STATE="$work/state" STUB_DATA="$work/data"
# The instance's root application prunes nothing: `start` must keep that.
running() {
  echo 1 > "$work/state/replicas"
  echo pod/forgejo-0 > "$work/state/pods"
  echo '{"items": []}' > "$work/state/pods.json"
  echo '{"prune":false,"selfHeal":true}' > "$work/state/sync-root"
  echo '{"prune":true,"selfHeal":true}' > "$work/state/sync-forgejo"
  rm -f "$work/state/kept-root" "$work/state/kept-forgejo"
  : > "$work/state/log"
}
changes() { grep -cE '^(patch|scale|apply|create|delete|exec)' "$work/state/log" || true; }

# A volume: repositories, a database, a hidden file, a link, an empty directory, lost+found.
mkdir -p "$work/data/git/gitea-repositories/org/repo.git/objects" "$work/data/gitea/conf" \
  "$work/data/empty" "$work/data/lost+found"
echo db > "$work/data/gitea/forgejo.db"
echo ini > "$work/data/gitea/conf/app.ini"
echo obj > "$work/data/git/gitea-repositories/org/repo.git/objects/x"
echo hidden > "$work/data/.ssh-key"
chmod 0660 "$work/data/.ssh-key"
ln -s gitea "$work/data/link"
echo kept > "$work/data/lost+found/inode"
listing() { (cd "$work/data" && find . -printf '%p %m\n' | LC_ALL=C sort && cat gitea/forgejo.db .ssh-key && readlink link); }
before="$(listing)"

echo "==> forge-volume.sh"
"$script" manifest backup | yq -e '.spec.volumes[0].persistentVolumeClaim.readOnly == true' > /dev/null \
  || fail "the backup's helper pod must mount the volume read-only"
"$script" manifest restore | yq -e '.spec.containers[0].volumeMounts[0].readOnly == false' > /dev/null \
  || fail "the restore's helper pod must mount the volume read-write"
ok "helper pods: read-only for the backup, read-write for the restore"

running
"$script" stop --dry-run > /dev/null
[ "$(changes)" = 0 ] || fail "stop --dry-run changed the cluster: $(cat "$work/state/log")"
ok "stop --dry-run changes nothing"

if "$script" backup "$work/copy.tar" 2> "$work/err"; then fail "backup ran while Forgejo runs"; fi
grep -q "replicas" "$work/err" || fail "backup refused for another reason: $(cat "$work/err")"
[ "$(changes)" = 0 ] || fail "a refused backup changed the cluster"
echo 0 > "$work/state/replicas"; : > "$work/state/pods"
if "$script" backup "$work/copy.tar" 2> "$work/err"; then fail "backup ran while Argo CD syncs"; fi
grep -q "automatic sync" "$work/err" || fail "backup refused for another reason: $(cat "$work/err")"
ok "backup refuses while Forgejo runs or Argo CD syncs"

running
"$script" stop > /dev/null
if [ -n "$(cat "$work/state/sync-root")" ] || [ -n "$(cat "$work/state/sync-forgejo")" ] \
  || [ "$(cat "$work/state/replicas")" != 0 ]; then
  fail "stop left Forgejo or Argo CD's sync on"
fi
[ "$(grep -n '^patch' "$work/state/log" | head -1 | grep -c 'root')" = 1 ] \
  || fail "stop must turn off the sync of root before forgejo's"
[ "$(cat "$work/state/kept-root")" = '{"prune":false,"selfHeal":true}' ] \
  || fail "stop did not keep root's policy: $(cat "$work/state/kept-root")"
"$script" stop > /dev/null
[ "$(cat "$work/state/kept-root")" = '{"prune":false,"selfHeal":true}' ] \
  || fail "a second stop overwrote root's kept policy: $(cat "$work/state/kept-root")"
ok "stop: sync of root (its policy kept) then forgejo off, Forgejo scaled to 0"

# Another pod still reads the volume (a K8up job of a volume backup, for example).
cat > "$work/state/pods.json" <<'JSON'
{"items": [{"metadata": {"name": "backup-volume-1-x"}, "status": {"phase": "Running"},
  "spec": {"volumes": [{"name": "data", "persistentVolumeClaim": {"claimName": "forgejo-data"}}]}},
 {"metadata": {"name": "backup-volume-0-y"}, "status": {"phase": "Succeeded"},
  "spec": {"volumes": [{"name": "data", "persistentVolumeClaim": {"claimName": "forgejo-data"}}]}}]}
JSON
if "$script" backup "$work/copy.tar" 2> "$work/err"; then fail "backup ran while another pod mounts the volume"; fi
if ! grep -q "backup-volume-1-x" "$work/err" || grep -q "backup-volume-0-y" "$work/err"; then
  fail "backup refused for another reason, or named an ended pod: $(cat "$work/err")"
fi
echo '{"items": []}' > "$work/state/pods.json"
ok "backup refuses while another running pod mounts the volume"

"$script" backup "$work/copy.tar" > /dev/null
if [ ! -f "$work/copy.tar" ] || [ ! -f "$work/copy.tar.sha256" ]; then
  fail "backup wrote no file or no checksum"
fi
! tar -tf "$work/copy.tar" | grep -q 'lost+found' || fail "the copy holds lost+found"
if "$script" backup "$work/copy.tar" 2> /dev/null; then fail "backup overwrote an existing file"; fi
ok "backup writes the copy and its checksum, without lost+found, and never overwrites"

# The upgrade changes the volume; the restore brings it back.
echo migrated > "$work/data/gitea/forgejo.db"
echo new > "$work/data/new-file"
rm -rf "$work/data/git/gitea-repositories/org"
: > "$work/state/log"
if "$script" restore "$work/copy.tar" 2> "$work/err"; then fail "restore ran without --confirm"; fi
grep -q -- "--confirm" "$work/err" || fail "restore refused for another reason: $(cat "$work/err")"
"$script" restore "$work/copy.tar" --dry-run > /dev/null
[ "$(changes)" = 0 ] || fail "restore --dry-run changed the cluster"
cp "$work/copy.tar" "$work/bad.tar" && cp "$work/copy.tar.sha256" "$work/bad.tar.sha256"
sed -i 's/copy.tar/bad.tar/' "$work/bad.tar.sha256"
echo x >> "$work/bad.tar"
if "$script" restore "$work/bad.tar" --confirm > /dev/null 2> "$work/err"; then fail "restore took a damaged file"; fi
grep -q "does not match" "$work/err" || fail "restore refused for another reason: $(cat "$work/err")"
[ "$(changes)" = 0 ] || fail "a refused restore changed the cluster"
ok "restore refuses without --confirm or with a damaged file, and --dry-run changes nothing"

"$script" restore "$work/copy.tar" --confirm > /dev/null
[ "$(listing)" = "$before" ] || { diff <(echo "$before") <(listing) >&2; fail "the restored volume differs"; }
ok "restore brings the volume back as it was, lost+found kept"

"$script" start > /dev/null
[ -n "$(cat "$work/state/sync-root")" ] || fail "start left the sync of root off"
if [ "$(cat "$work/state/sync-root")" != '{"prune":false,"selfHeal":true}' ] || [ -n "$(cat "$work/state/kept-root")" ]; then
  fail "start did not put back root's own policy: $(cat "$work/state/sync-root")"
fi
"$script" start > /dev/null
[ "$(cat "$work/state/sync-root")" = '{"prune":false,"selfHeal":true}' ] || fail "a second start changed root's policy"
ok "start puts back root's own policy, once"
"$script" --help 2> /dev/null || fail "--help must exit 0"

echo "==> restore-snapshot.sh (the restore in the cluster)"
restore="$root/scripts/forge/restore-snapshot.sh"
id=e7ab60d6
running
if "$script" check 2> "$work/err"; then fail "check passes while Forgejo runs"; fi
grep -q replicas "$work/err" || fail "check refused for another reason: $(cat "$work/err")"
if "$restore" "$id" 2> "$work/err"; then fail "the restore ran without --confirm"; fi
grep -q -- "--confirm" "$work/err" || fail "the restore refused for another reason: $(cat "$work/err")"
"$restore" "$id" --dry-run > "$work/out"
[ "$(changes)" = 0 ] || fail "the restore's --dry-run changed the cluster: $(cat "$work/state/log")"
grep -q "Job forgejo/forge-restore" "$work/out" || fail "the restore's --dry-run does not name its Job"
ok "the restore refuses without --confirm, --dry-run changes nothing, check refuses while Forgejo runs"

running
echo '1//SuccessCriteriaMet Complete' > "$work/state/job-state"
"$restore" "$id" --confirm > "$work/out" 2>&1 || { cat "$work/out" >&2; fail "the restore failed"; }
# (The ConfigMap is rendered by `create --dry-run=client` and applied in one pipeline: only the apply counts.)
order="$(grep -nE '^(scale|delete job|apply|create -f|delete configmap)' "$work/state/log" | cut -d: -f2- | cut -d' ' -f1-2 | xargs)"
[[ "$order" == "scale deployment delete job apply -f create -f delete job delete configmap" ]] \
  || fail "the restore's order (Forgejo stopped, an old Job deleted, the scripts, the Job, both deleted): $order"
yq -e ".kind == \"Job\" and .spec.template.spec.containers[0].command[-1] == \"$id\"" "$work/state/job.yaml" > /dev/null \
  || fail "the Job does not restore the snapshot $id"
for file in restore_in_cluster.py restore_layout.py; do
  grep -q -- "--from-file=$file=$root/scripts/forge/$file" "$work/state/configmap" \
    || fail "the Job's scripts are not this clone's: $(cat "$work/state/configmap")"
done
if grep -qE '^exec' "$work/state/log"; then fail "the restore streams through kubectl exec"; fi
grep -q "Done: the volume holds the snapshot" "$work/out" || fail "the restore does not print the Job's log"
grep -q "Forgejo is stopped" "$work/out" || fail "the restore does not say Forgejo is left stopped"
[ "$(cat "$work/state/replicas")" = 0 ] || fail "the restore started Forgejo"
ok "the restore: Forgejo stopped, the Job created with this clone's scripts, its log printed, both deleted; no exec"

# A Job whose pod was never admitted: Failed by its condition, no failed pod.
running
echo '//FailureTarget Failed' > "$work/state/job-state"
echo 'error: restic snapshots failed (exit 1): the repository, or the snapshot' > "$work/state/job-log"
if "$restore" "$id" --confirm > "$work/out" 2>&1; then fail "a failed restore Job succeeds"; fi
sed -n "/^--- The Job's log:/,\$p" "$work/out" | grep -q 'error: restic snapshots failed' \
  || { cat "$work/out" >&2; fail "a failed restore does not print the Job's log"; }
grep -q "the volume is unchanged unless the log says" "$work/out" || fail "a failed restore does not say whether the volume changed"
if grep -qE '^delete (job|configmap)' <(sed -n '/^create -f/,$p' "$work/state/log"); then fail "a failed restore deletes its Job (its log)"; fi
rm -f "$work/state/job-state" "$work/state/job-log"
ok "a failed restore Job (by its condition): its log, the Job kept, said"

# A restore Job still running (a session cut): never deleted, and Forgejo never started on it.
running
echo 1 > "$work/state/job-active"
if "$restore" "$id" --confirm > "$work/out" 2>&1; then fail "the restore ran over a running restore Job"; fi
grep -q "is still running" "$work/out" || fail "the restore refused for another reason: $(cat "$work/out")"
[ "$(changes)" = 0 ] || fail "the restore changed the cluster while a restore Job runs: $(cat "$work/state/log")"
if "$script" start > "$work/out" 2>&1; then fail "start ran while a restore Job runs"; fi
grep -q "is still running" "$work/out" || fail "start refused for another reason: $(cat "$work/out")"
[ "$(changes)" = 0 ] || fail "start changed the cluster while a restore Job runs"
rm -f "$work/state/job-active"
ok "a restore Job still running: the restore and start refuse, nothing changed"
