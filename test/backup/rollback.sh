#!/usr/bin/env bash
# Test of the rollback of a stateful service (scripts/backup/rollback.sh, sync-hold.sh;
# docs/backup.md#rollback) on a simulated upgrade of the forge, against a fake kubectl
# (test/backup/fake-kubectl.py) that plays the cluster, K8up and Argo CD: the forge upgraded from
# 15 to 17, its pre-upgrade copy recorded by the hook, Argo CD's history, and the instance's own
# Application above root. The forge's restore is a stub that records what it was given and
# whether Argo CD's sync was held at that time. Checks:
#   - the refusals: no pre-upgrade copy, no --confirm, a copy of another upgrade, a history that
#     lost the deployment before the upgrade, a copy of what the forge holds now that fails; none
#     changes anything;
#   - --dry-run says what is lost (the snapshots taken since) and changes nothing;
#   - the rollback, in order: the pre-rollback copy, the sync held from the top (instance-root,
#     root, forgejo), the mark, the data put back while the sync is held, the data's version, then
#     one sync of forgejo to the revisions of its deployment before the upgrade, hooks included;
#   - a second rollback to the same copy is refused; --finish gives the policies back, from the top;
#   - a rollback stopped by a failed restore, or a failed sync, says so and resumes there when run
#     again, without a second pre-rollback copy;
#   - sync-hold.sh finds the chain through annotation and label tracking, and keeps the first policy
#     when holding twice.
#
# Requires: bash, python3, yq (v4).
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "    ok: $*"; }

# A copy of the scripts, with a stub of the forge's restore in place of the real one.
tree=$work/tree
mkdir -p "$tree/scripts/backup" "$tree/scripts/forge" "$tree/values/forgejo" "$work/bin" "$work/run"
cp "$root"/scripts/backup/{rollback,sync-hold,backup-now}.sh "$tree/scripts/backup/"
cp "$root/values/forgejo/backup.yaml" "$tree/values/forgejo/"
restore=$(yq '.backup.restore.script' "$root/values/forgejo/backup.yaml")
[[ "$restore" == scripts/forge/restore-snapshot.sh && -x "$root/$restore" ]] || fail "the forge declares no restore script: $restore"
cat > "$tree/$restore" <<'STUB'
#!/usr/bin/env bash
# Stub of the forge's restore: records its arguments, its directory, and the Applications whose
# automatic sync is off.
set -euo pipefail
held=$(python3 -c 'import json, os, sys
s = json.load(open(os.environ["FAKE_STATE"]))
print(" ".join(sorted(k.split("/")[2] for k, o in s["objects"].items()
    if k.startswith("application/") and not o.get("spec", {}).get("syncPolicy", {}).get("automated"))))')
echo "$* | $PWD | held: $held" >> "$FAKE_RESTORE_LOG"
[ ! -e "$FAKE_RESTORE_FAILS" ] || { echo "restore: the snapshot cannot be fetched" >&2; exit 1; }
STUB
chmod +x "$tree/$restore"
ln -s "$root/test/backup/fake-kubectl.py" "$work/bin/kubectl"
export FAKE_STATE=$work/state.json FAKE_LOG=$work/kubectl.log FAKE_RESTORE_LOG=$work/restore.log FAKE_RESTORE_FAILS=$work/restore-fails
policy='{"prune":true,"selfHeal":true}'

# The cluster after the upgrade of the forge from 15 to 17: the copy taken at 10:00 by the hook;
# Argo CD's history: two deployments before (the last at 09:00), the upgrade's at 10:05.
reset() {
  python3 - "$FAKE_STATE" <<'PY'
import json, sys
auto = {"prune": True, "selfHeal": True}
def app(name, manager=None, label=False, history=None):
    meta = {"name": name, "namespace": "argocd"}
    if manager and label:
        meta["labels"] = {"app.kubernetes.io/instance": manager}
    elif manager:
        meta["annotations"] = {"argocd.argoproj.io/tracking-id": f"{manager}:argoproj.io/Application:argocd/{name}"}
    a = {"metadata": meta, "spec": {"destination": {"namespace": "forgejo" if name == "forgejo" else "argocd"}, "syncPolicy": {"automated": dict(auto)}}}
    if history:
        a["status"] = {"history": history}
    return a
src = lambda rev: [{"repoURL": "oci://forge", "chart": "forgejo", "targetRevision": "17.3.5"}, {"repoURL": "https://example.com/factory.git", "ref": "factory", "targetRevision": rev}]
history = [
    {"id": 7, "deployedAt": "2026-12-27T09:00:00Z", "revisions": ["17.3.5", "aaa"], "sources": src("v1")},
    {"id": 8, "deployedAt": "2026-12-28T09:00:00Z", "revisions": ["17.3.5", "bbb"], "sources": src("v2")},
    {"id": 9, "deployedAt": "2026-12-28T10:05:00Z", "revisions": ["17.3.5", "ccc"], "sources": src("v3")},
]
snap = lambda i, d: {"spec": {"id": i * 64, "date": d, "paths": ["/forgejo-forgejo.tar"]}}
objects = {
    "application/argocd/instance-root": app("instance-root"),
    "application/argocd/root": app("root", "instance-root"),
    "application/argocd/forgejo": app("forgejo", "root", label=True, history=history),
    "configmap/forgejo/forgejo-data-version": {"metadata": {"name": "forgejo-data-version"}, "data": {"version": "17.0.5-rootless"}},
    "configmap/forgejo/forgejo-pre-upgrade": {"metadata": {"name": "forgejo-pre-upgrade"}, "data": {
        "service": "forgejo", "from": "15.0.14-rootless", "to": "17.0.5-rootless", "snapshot": "a" * 64,
        "snapshotDate": "2026-12-28T10:00:05Z", "takenAt": "2026-12-28T10:00:00Z", "backup": "forgejo-pre-upgrade-20261228-100000"}},
    "schedule/forgejo/forgejo": {"apiVersion": "k8up.io/v1", "kind": "Schedule", "metadata": {"name": "forgejo"}, "spec": {
        "backend": {"s3": {"bucketSecretKey": "S3_BUCKET"}}, "podConfigRef": {"name": "forgejo-backup"},
        "backup": {"schedule": "17 2 * * *", "tags": ["forgejo", "scheduled"]}}},
    "snapshot/forgejo/old": snap("0", "2026-12-28T02:17:00Z"),
    "snapshot/forgejo/pre": snap("a", "2026-12-28T10:00:05Z"),
    "snapshot/forgejo/since": snap("b", "2026-12-29T02:17:00Z"),
}
json.dump({"objects": objects}, open(sys.argv[1], "w"))
PY
  : > "$FAKE_LOG"
  : > "$FAKE_RESTORE_LOG"
}
state() { python3 -c 'import json, sys; s = json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$FAKE_STATE" "$1"; }
rb() { (cd "$work/run" && PATH="$work/bin:$PATH" "$tree/scripts/backup/rollback.sh" "$@"); }
changes() { grep -E ' (patch|apply|create) ' "$FAKE_LOG" || true; }

echo "==> Refusals"
reset
python3 - "$FAKE_STATE" <<'PY'
import json, sys
s = json.load(open(sys.argv[1])); del s["objects"]["configmap/forgejo/forgejo-pre-upgrade"]; json.dump(s, open(sys.argv[1], "w"))
PY
if rb forgejo --confirm > "$work/out" 2>&1; then fail "a rollback without a pre-upgrade copy runs"; fi
grep -q "no copy of forgejo taken before an upgrade" "$work/out" || { cat "$work/out"; fail "no pre-upgrade copy: not said"; }
[ -z "$(changes)" ] || fail "a refused rollback changed the cluster: $(changes)"
ok "no pre-upgrade copy: refused, nothing changed"

reset
if rb forgejo > "$work/out" 2>&1; then fail "a rollback without --confirm runs"; fi
grep -q "give --confirm" "$work/out" || { cat "$work/out"; fail "without --confirm: not said"; }
grep -q "LOST: everything forgejo stored since 2026-12-28T10:00:00Z" "$work/out" || { cat "$work/out"; fail "what is lost is not said"; }
[[ -z "$(changes)" && ! -s "$FAKE_RESTORE_LOG" ]] || fail "a rollback without --confirm changed something"
ok "without --confirm: the plan and what is lost, nothing changed"

reset
python3 - "$FAKE_STATE" <<'PY'
import json, sys
s = json.load(open(sys.argv[1])); s["objects"]["configmap/forgejo/forgejo-data-version"]["data"]["version"] = "18.0.0-rootless"; json.dump(s, open(sys.argv[1], "w"))
PY
if rb forgejo --confirm > "$work/out" 2>&1; then fail "a rollback to the copy of another upgrade runs"; fi
grep -q "not the one to roll back to" "$work/out" || { cat "$work/out"; fail "a copy of another upgrade: not said"; }
[ -z "$(changes)" ] || fail "a refused rollback changed the cluster"
ok "a copy of another upgrade: refused"

reset
python3 - "$FAKE_STATE" <<'PY'
import json, sys
s = json.load(open(sys.argv[1])); h = s["objects"]["application/argocd/forgejo"]["status"]["history"]; del h[:2]; json.dump(s, open(sys.argv[1], "w"))
PY
if rb forgejo --confirm > "$work/out" 2>&1; then fail "a rollback without the deployment before the upgrade runs"; fi
grep -q "no longer holds its deployment before the" "$work/out" || { cat "$work/out"; fail "history: not said"; }
[ -z "$(changes)" ] || fail "a refused rollback changed the cluster"
ok "a history without the deployment before the upgrade: refused"

reset
python3 - "$FAKE_STATE" <<'PY'
import json, sys
s = json.load(open(sys.argv[1])); s["backupFails"] = True; json.dump(s, open(sys.argv[1], "w"))
PY
if rb forgejo --confirm > "$work/out" 2>&1; then fail "a rollback whose pre-rollback copy fails runs"; fi
grep -q -- "--without-copy rolls back without it" "$work/out" || { cat "$work/out"; fail "a failed copy: not said"; }
[[ -z "$(grep -E ' patch ' "$FAKE_LOG" || true)" && ! -s "$FAKE_RESTORE_LOG" ]] || fail "a failed copy did not stop the rollback"
ok "the copy of what the forge holds now fails: stopped before anything else"

echo "==> --dry-run"
reset
rb forgejo --dry-run > "$work/out" 2>&1 || { cat "$work/out"; fail "--dry-run failed"; }
for want in "from 17.0.5-rootless to 15.0.14-rootless" "instance-root > root > forgejo" \
  "LOST: everything forgejo stored since 2026-12-28T10:00:00Z" "2026-12-29T02:17:00Z  $(printf 'b%.0s' {1..64})" \
  "deployment of 2026-12-28T09:00:00Z (revisions 17.3.5, bbb)"; do
  grep -qF -- "$want" "$work/out" || { cat "$work/out"; fail "--dry-run does not say: $want"; }
done
grep -qF "2026-12-28T02:17:00Z" "$work/out" && fail "--dry-run lists a snapshot older than the copy as lost"
[ -z "$(changes)" ] || fail "--dry-run changed the cluster: $(changes)"
grep -q -- "$(printf 'a%.0s' {1..64}) --dry-run" "$FAKE_RESTORE_LOG" || fail "--dry-run does not ask the restore for its own dry run"
ok "--dry-run: the plan, what is lost, nothing changed"

echo "==> The rollback"
reset
rb forgejo --confirm > "$work/out" 2>&1 || { cat "$work/out" "$FAKE_LOG"; fail "the rollback failed"; }
grep -q "Done: forgejo runs 15.0.14-rootless again" "$work/out" || { cat "$work/out"; fail "the rollback does not say it is done"; }
# 1. The copy of what it holds now, before anything else changes.
first_change=$(changes | head -1)
[[ "$first_change" == *"create -f -"* ]] || fail "the first change is not the pre-rollback copy: $first_change"
[[ "$(state 's["objects"][[k for k in s["objects"] if k.startswith("backup/")][0]]["spec"]["tags"]')" == *"'pre-rollback'"*"'forgejo-17.0.5-rootless'"* ]] \
  || fail "the pre-rollback copy's tags: $(state '[o["spec"]["tags"] for k, o in s["objects"].items() if k.startswith("backup/")]')"
# 2. The sync held from the top, then the mark, then the data.
order=$(changes | sed -E 's/^-n [a-z-]+ //' | awk '{print $1, $2, $3}' | xargs)
[[ "$order" == "create -f - patch applications.argoproj.io instance-root patch applications.argoproj.io root patch applications.argoproj.io forgejo apply -f - patch configmap forgejo-data-version apply -f - patch applications.argoproj.io forgejo apply -f -" ]] \
  || fail "the order of the changes: $order"
[[ "$(cat "$FAKE_RESTORE_LOG")" == "$(printf 'a%.0s' {1..64}) --confirm | $work/run | held: forgejo instance-root root" ]] \
  || fail "the restore: $(cat "$FAKE_RESTORE_LOG") (expected the snapshot, --confirm, the current directory, every sync held)"
[[ "$(state 's["objects"]["configmap/forgejo/forgejo-rollback"]["data"]["rolledBackFrom"]')" == 17.0.5-rootless ]] || fail "the mark"
[[ "$(state 's["objects"]["configmap/forgejo/forgejo-rollback"]["data"]["step"]')" == "done" ]] || fail "the mark does not say the rollback is done"
[[ "$(state 's["objects"]["configmap/forgejo/forgejo-data-version"]["data"]["version"]')" == 15.0.14-rootless ]] \
  || fail "the data's version is not the copy's"
# 3. One sync of forgejo, to its deployment before the upgrade, with hooks, while held.
[[ "$(state 'len(s["synced"])')" == 1 ]] || fail "forgejo is synced $(state 'len(s["synced"])') times"
[[ "$(state 's["synced"][0]["sync"]["revisions"]')" == "['17.3.5', 'bbb']" ]] || fail "the sync's revisions: $(state 's["synced"][0]["sync"]["revisions"]')"
[[ "$(state 's["synced"][0]["sync"]["sources"][1]["targetRevision"]')" == v2 ]] || fail "the sync's sources are not those of the deployment before the upgrade"
[[ "$(state 's["synced"][0]["sync"]["syncStrategy"]')" == "{'hook': {}}" ]] || fail "the sync runs without hooks"
[[ "$(state 's["synced"][0]["held"]')" == "['forgejo', 'instance-root', 'root']" ]] || fail "the sync is not held during the rollback"
ok "the copy, the sync held from the top, the mark, the data, then the previous version"

if rb forgejo --confirm > "$work/out" 2>&1; then fail "a second rollback to the same copy runs"; fi
grep -q "rolled back to this copy already" "$work/out" || { cat "$work/out"; fail "a second rollback: not said"; }
ok "a second rollback to the same copy: refused"

: > "$FAKE_LOG"
rb forgejo --finish > "$work/out" 2>&1 || { cat "$work/out"; fail "--finish failed"; }
order=$(grep ' patch ' "$FAKE_LOG" | awk '{print $5}' | xargs)
[[ "$order" == "instance-root root forgejo" ]] || fail "--finish gives the sync back in the order: $order"
for app in instance-root root forgejo; do
  [[ "$(state "s['objects']['application/argocd/$app']['spec']['syncPolicy'].get('automated')")" == "{'prune': True, 'selfHeal': True}" ]] \
    || fail "--finish does not give $app its policy back"
  [[ "$(state "s['objects']['application/argocd/$app']['metadata'].get('annotations', {}).get('technocomplex.io/held-automated')")" == None ]] \
    || fail "--finish leaves the kept policy on $app"
done
[[ "$(state '"configmap/forgejo/forgejo-rollback" in s["objects"]')" == True ]] || fail "--finish removes the mark (the hook still needs it)"
ok "--finish: the policies back, from the top; the mark kept"

echo "==> A rollback stopped on the way resumes where it stopped"
reset
touch "$FAKE_RESTORE_FAILS"
if rb forgejo --confirm > "$work/out" 2>&1; then fail "a rollback whose restore fails succeeds"; fi
grep -q "stopped at the restore: Argo CD's automatic sync stays held" "$work/out" || { cat "$work/out"; fail "a failed restore: not said"; }
[[ "$(state 's["objects"]["configmap/forgejo/forgejo-rollback"]["data"]["step"]')" == restore ]] || fail "the mark does not say the restore is to do"
rm "$FAKE_RESTORE_FAILS"
backups=$(state 'len([k for k in s["objects"] if k.startswith("backup/")])')
rb forgejo --confirm > "$work/out" 2>&1 || { cat "$work/out"; fail "the resumed rollback failed"; }
grep -q "it resumes at the restore" "$work/out" || { cat "$work/out"; fail "the resumed rollback does not say so"; }
[[ "$(state 'len([k for k in s["objects"] if k.startswith("backup/")])')" == "$backups" ]] || fail "the resumed rollback takes the pre-rollback copy again"
[[ "$(wc -l < "$FAKE_RESTORE_LOG")" == 2 && "$(state 'len(s["synced"])')" == 1 ]] || fail "the resumed rollback does not restore, then sync, once"
ok "a failed restore: the sync held, said; run again, it restores and syncs, without a second copy"
reset
python3 - "$FAKE_STATE" <<'PY'
import json, sys
s = json.load(open(sys.argv[1])); s["syncPhase"] = "Failed"; json.dump(s, open(sys.argv[1], "w"))
PY
if rb forgejo --confirm > "$work/out" 2>&1; then fail "a rollback whose sync fails succeeds"; fi
grep -q "stopped at the sync" "$work/out" || { cat "$work/out"; fail "a failed sync: not said"; }
python3 - "$FAKE_STATE" <<'PY'
import json, sys
s = json.load(open(sys.argv[1])); s["syncPhase"] = "Succeeded"; json.dump(s, open(sys.argv[1], "w"))
PY
rb forgejo --confirm > "$work/out" 2>&1 || { cat "$work/out"; fail "the resumed rollback failed"; }
[[ "$(wc -l < "$FAKE_RESTORE_LOG")" == 1 && "$(state 'len(s["synced"])')" == 2 ]] || fail "the resumed rollback restores again, or does not sync"
ok "a failed sync: run again, it syncs, without restoring again"

echo "==> sync-hold.sh"
reset
hold() { PATH="$work/bin:$PATH" "$tree/scripts/backup/sync-hold.sh" "$@"; }
[[ "$(hold chain forgejo | xargs)" == "forgejo root instance-root" ]] || fail "the chain: $(hold chain forgejo | xargs)"
hold hold forgejo > /dev/null
python3 - "$FAKE_STATE" <<'PY'
import json, sys
s = json.load(open(sys.argv[1])); s["objects"]["application/argocd/root"]["spec"]["syncPolicy"]["automated"] = {"prune": False}; json.dump(s, open(sys.argv[1], "w"))
PY
hold hold forgejo > /dev/null
[[ "$(state "s['objects']['application/argocd/root']['metadata']['annotations']['technocomplex.io/held-automated']")" == "$policy" ]] \
  || fail "holding twice overwrote the first policy"
hold release forgejo --dry-run > "$work/out"
[[ "$(state "s['objects']['application/argocd/forgejo']['spec']['syncPolicy'].get('automated')")" == None ]] || fail "release --dry-run changed something"
# A policy kept by forge-volume.sh stop before it used sync-hold.sh is given back too.
python3 - "$FAKE_STATE" <<'PY'
import json, sys
s = json.load(open(sys.argv[1])); a = s["objects"]["application/argocd/root"]["metadata"]["annotations"]
a["technocomplex.io/forge-volume-automated"] = a.pop("technocomplex.io/held-automated"); json.dump(s, open(sys.argv[1], "w"))
PY
hold release forgejo > /dev/null
[[ "$(state "s['objects']['application/argocd/root']['spec']['syncPolicy'].get('automated')")" == "{'prune': True, 'selfHeal': True}" ]] \
  || fail "the policy kept by the former forge-volume.sh stop is not given back"
[[ "$(state "s['objects']['application/argocd/root']['metadata']['annotations']")" == *"argocd.argoproj.io/tracking-id"* \
  && "$(state "s['objects']['application/argocd/root']['metadata']['annotations']")" != *"forge-volume-automated"* ]] \
  || fail "the former annotation is left"
ok "the chain by annotation and label tracking; the first policy kept; --dry-run; the former annotation"

echo "OK: the rollback of a stateful service"
