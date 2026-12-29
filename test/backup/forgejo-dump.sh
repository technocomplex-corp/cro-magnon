#!/usr/bin/env bash
# The forge's backup and restore, without a cluster (docs/backup.md#tests), with Forgejo's own
# binary (VERSION, default `pinned`: the forgejo Application's image):
#   1. a live Forgejo laid out as the chart does (app.ini in <data>/gitea/conf, SQLite, packages,
#      Actions), with content: an account, an organization, a repository with a branch, a pull
#      request and an issue, a package, and two runner registrations;
#   2. its backup command, the annotation of its declaration (values/forgejo/backup.yaml) that K8up
#      runs, while it runs: what it prints must be a whole tar with the database's export;
#   3. the restore's own steps (docs/forge.md#restore): scripts/forge/restore_in_cluster.py, what
#      the restore Job runs, with a stub of restic that serves the dump, refuses a dump cut short
#      and leaves the volume as it was, then replaces a volume's old content (lost+found kept) with
#      the dump laid out, the same entries as forge-volume.sh `from-dump` writes (which refuses a
#      cut dump too); a second Forgejo starts on that volume and holds the same repositories,
#      branches, pull requests, issues, accounts, runners and package as the live one;
#   4. a dump taken while CI creates an Actions task: forgejo dump reads each table on its own, so
#      the export may hold a task's steps and output without the task. On Forgejo's own schema, the
#      export imported as is makes the next task fail on its steps (as after the restore that
#      stopped every runner); laid out by restore_layout.py, the orphaned rows are gone and a new
#      task takes an id above the lost one.
#
# Requires: python3 (>= 3.12), curl, tar, sha256sum, yq (v4). Downloads Forgejo's binary (checked
# against its pinned checksum) into FORGEJO_CACHE (default ~/.cache/forgejo-test).
set -euo pipefail
shopt -s inherit_errexit

root="$(cd "$(dirname "$0")/../.." && pwd)"
version="${VERSION:-pinned}"
[ "$version" != pinned ] || version="$(yq '.image.tag | sub("-rootless$", "")' "$root/values/forgejo/values.yaml")"
# SHA-256 of Forgejo's linux-amd64 binaries, from their release's .sha256 files; a new version is
# added with its checksum.
declare -A sha256=(
  [15.0.14]=94196168d6cbe0046450f480160a2025d8f310a0da9f67c275e6db2ee8855031
  [17.0.5]=01d198eadd0f992aea4c8de3a4719f2639e3475f2252d691f506663e490c865d
)
[ -n "${sha256[$version]:-}" ] || { echo "FAIL: no pinned checksum for Forgejo $version in $0" >&2; exit 1; }
cache="${FORGEJO_CACHE:-$HOME/.cache/forgejo-test}"
work="$(mktemp -d)"
pids=()
cleanup() {
  for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null || true; done
  wait 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

echo "==> Forgejo $version"
mkdir -p "$cache"
binary="$cache/forgejo-$version"
if ! echo "${sha256[$version]}  $binary" | sha256sum -c --status 2>/dev/null; then
  curl -fsSL --retry 3 -o "$binary.part" \
    "https://code.forgejo.org/forgejo/forgejo/releases/download/v$version/forgejo-$version-linux-amd64"
  echo "${sha256[$version]}  $binary.part" | sha256sum -c --status || fail "the checksum of Forgejo $version differs"
  mv "$binary.part" "$binary"
  chmod +x "$binary"
fi

free_port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
# A Forgejo laid out as the chart does: DATA (the volume), app.ini in DATA/gitea/conf.
write_ini() { # DATA PORT
  mkdir -p "$1/gitea/conf" "$1/tmp"
  cat > "$1/gitea/conf/app.ini" <<EOF
APP_NAME = backup test
RUN_MODE = prod
WORK_PATH = $1

[server]
APP_DATA_PATH = $1
HTTP_ADDR = 127.0.0.1
HTTP_PORT = $2
ROOT_URL = http://127.0.0.1:$2/
DISABLE_SSH = true
START_SSH_SERVER = false
LFS_START_SERVER = true
OFFLINE_MODE = true

[database]
DB_TYPE = sqlite3
PATH = $1/forgejo.db

[repository]
ROOT = $1/git/gitea-repositories

[security]
INSTALL_LOCK = true
SECRET_KEY = $secret_key
INTERNAL_TOKEN = $internal_token

[log]
MODE = console
LEVEL = Warn

[service]
DISABLE_REGISTRATION = true

[session]
PROVIDER = db

[packages]
ENABLED = true

[actions]
ENABLED = true

[mailer]
ENABLED = false

[cron.update_checker]
ENABLED = false
EOF
}
fj() { # DATA ARGS...: Forgejo's command, with the chart's environment
  local data=$1
  shift
  GITEA_APP_INI="$data/gitea/conf/app.ini" GITEA_CUSTOM="$data/gitea" GITEA_WORK_DIR="$data" \
    GITEA_TEMP="$data/tmp" TMPDIR="$data/tmp" HOME="$data/tmp" "$binary" "$@"
}
start() { # DATA PORT LOG
  fj "$1" web > "$3" 2>&1 &
  pids+=($!)
  for _ in $(seq 120); do
    if curl -fsS -o /dev/null "http://127.0.0.1:$2/api/healthz" 2>/dev/null; then return 0; fi
    sleep 1
  done
  cat "$3" >&2
  fail "Forgejo does not answer on port $2"
}

secret_key="$(fj "$work" generate secret SECRET_KEY)"
internal_token="$(fj "$work" generate secret INTERNAL_TOKEN)"
admin_password="test-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"

echo "==> 1. The live forge, with content"
live="$work/live" live_port="$(free_port)"
write_ini "$live" "$live_port"
fj "$live" migrate > /dev/null
fj "$live" admin user create --username forge-admin --password "$admin_password" --email admin@example.com \
  --admin --must-change-password=false > /dev/null
for runner in forge-runner forge-runner-fresh; do
  fj "$live" forgejo-cli actions register --name "$runner" --labels docker \
    --secret "$(head -c 20 /dev/urandom | od -An -tx1 | tr -d ' \n')" > /dev/null
done
start "$live" "$live_port" "$work/live.log"
api() { # PORT METHOD PATH [JSON]
  curl -fsS -u "forge-admin:$admin_password" -X "$2" -H 'Content-Type: application/json' \
    ${4:+--data "$4"} "http://127.0.0.1:$1/api/v1$3"
}
api "$live_port" POST /admin/users \
  "{\"username\":\"alice\",\"email\":\"alice@example.com\",\"password\":\"$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')Aa1\",\"must_change_password\":false}" > /dev/null
api "$live_port" POST /orgs '{"username":"acme"}' > /dev/null
api "$live_port" POST /orgs/acme/repos '{"name":"demo","auto_init":true,"default_branch":"main","private":true}' > /dev/null
api "$live_port" POST /repos/acme/demo/contents/feature.txt \
  "{\"content\":\"$(printf 'a feature\n' | base64)\",\"message\":\"feat: a feature\",\"new_branch\":\"feature\"}" > /dev/null
api "$live_port" POST /repos/acme/demo/pulls '{"head":"feature","base":"main","title":"feat: a feature"}' > /dev/null
api "$live_port" POST /repos/acme/demo/issues '{"title":"An issue"}' > /dev/null
head -c 100000 /dev/urandom > "$work/tool.bin"
curl -fsS -u "forge-admin:$admin_password" -X PUT --upload-file "$work/tool.bin" \
  "http://127.0.0.1:$live_port/api/packages/acme/generic/tool/1.0.0/tool.bin" > /dev/null
[ "$(api "$live_port" GET /admin/actions/runners | yq -p json 'length')" = 2 ] || fail "the live forge has no two runners"
echo "    alice, acme/demo (a branch, a pull request, an issue), package tool 1.0.0, two runners"

echo "==> 2. The backup command of Forgejo's pod, while Forgejo runs"
command="$(yq '.gitea.podAnnotations."k8up.io/backupcommand"' "$root/values/forgejo/backup.yaml")"
# K8up splits the annotation on spaces (and quotes, which it has none of) and runs it as is.
[[ "$command" =~ ^forgejo\ [A-Za-z0-9\ /._-]+$ ]] || fail "unexpected backup command: $command"
read -r -a argv <<<"${command#forgejo }"
# The pod's /tmp is the dump's --tempdir: here, the live forge's own.
for i in "${!argv[@]}"; do [ "${argv[$i]}" != /tmp ] || argv[i]="$live/tmp"; done
sleep 1
started=$SECONDS
fj "$live" "${argv[@]}" > "$work/forgejo-forgejo.tar" 2> "$work/dump.err" || { cat "$work/dump.err" >&2; fail "the backup command failed"; }
tar -tf "$work/forgejo-forgejo.tar" > "$work/dump.list" || fail "what the backup command prints is not a whole tar"
grep -qx 'forgejo-db.sql' "$work/dump.list" || fail "the dump has no forgejo-db.sql"
grep -q '^repos/acme/demo.git/' "$work/dump.list" || fail "the dump has no repository acme/demo"
grep -q '^data/packages/' "$work/dump.list" || fail "the dump has no packages"
grep -qx 'app.ini' "$work/dump.list" || fail "the dump has no app.ini"
echo "    $(du -k "$work/forgejo-forgejo.tar" | cut -f1) KiB in $((SECONDS - started)) s; on stderr: $(wc -l < "$work/dump.err") lines"

echo "==> 3. The restore: the restore Job's script, from-dump, a Forgejo on the restored volume"
volume_sh() { FORGEJO_DATA_ROOT="$live" PYTHONDONTWRITEBYTECODE=1 SQLITE_TMPDIR="$work" "$root/scripts/forge/forge-volume.sh" "$@"; }
head -c "$(( $(stat -c %s "$work/forgejo-forgejo.tar") / 2 ))" "$work/forgejo-forgejo.tar" > "$work/cut.tar"
if volume_sh from-dump "$work/cut.tar" "$work/cut-volume.tar" > "$work/cut.out" 2>&1; then fail "from-dump accepts a dump cut short"; fi
grep -q 'not a whole tar' "$work/cut.out" || { cat "$work/cut.out" >&2; fail "from-dump refuses a cut dump for another reason"; }
if [ -e "$work/cut-volume.tar" ] || [ -e "$work/cut-volume.tar.sha256" ]; then fail "from-dump wrote a file from a cut dump"; fi
volume_sh from-dump "$work/forgejo-forgejo.tar" "$work/volume.tar" | sed 's/^/    /'
(cd "$work" && sha256sum --check --quiet volume.tar.sha256) || fail "the volume's tar does not match its checksum"
# What the restore Job runs (scripts/forge/restore_in_cluster.py), with a stub of restic that
# serves this dump as the snapshot's one file, on a volume with old content and lost+found.
mkdir -p "$work/restic-bin"
cat > "$work/restic-bin/restic" <<'RESTIC'
#!/bin/sh
case $1 in
  snapshots) printf '[{"id":"%s","time":"2026-12-29T21:32:55Z","hostname":"forgejo","paths":["/forgejo-forgejo.tar"],"tags":["forgejo"]}]\n' "$(printf '%064d' 7)" ;;
  dump) cat "$FAKE_DUMP" ;;
  *) exit 2 ;;
esac
RESTIC
chmod +x "$work/restic-bin/restic"
copy="$work/copy" copy_port="$(free_port)"
mkdir -p "$copy/lost+found" "$copy/git/gitea-repositories/old/gone.git"
echo kept > "$copy/lost+found/inode"
echo old > "$copy/forgejo.db"
restore_job() { # DUMP: the Job's script on the copy's volume
  rm -rf "$work/scratch" && mkdir "$work/scratch"
  FAKE_DUMP="$1" RESTIC="$work/restic-bin/restic" SCRATCH="$work/scratch" DATA="$copy" SERVICE=forgejo NAMESPACE=forgejo \
    S3_ENDPOINT=https://account.r2.example.com S3_BUCKET=bucket FORGEJO_DATA_ROOT="$live" PYTHONDONTWRITEBYTECODE=1 \
    SQLITE_TMPDIR="$work" python3 "$root/scripts/forge/restore_in_cluster.py" latest
}
volume_listing() { (cd "$copy" && find . -mindepth 1 -path ./lost+found -prune -o -print | LC_ALL=C sort); }
old_listing="$(volume_listing)"
if restore_job "$work/cut.tar" > "$work/cut-job.out" 2>&1; then fail "the restore Job accepts a dump cut short"; fi
grep -q 'not a whole tar' "$work/cut-job.out" || { cat "$work/cut-job.out" >&2; fail "the restore Job refuses a cut dump for another reason"; }
[ "$(volume_listing)" = "$old_listing" ] || fail "the restore Job changed the volume on a cut dump"
restore_job "$work/forgejo-forgejo.tar" | sed 's/^/    /'
[ "$(cat "$copy/lost+found/inode")" = kept ] || fail "the restore Job did not keep lost+found"
[ ! -e "$copy/git/gitea-repositories/old" ] || fail "the restore Job left the volume's old content"
[ "$(volume_listing | sed 's#^\./##' | grep -v '^\.$')" = "$(tar -tf "$work/volume.tar" | sed 's#/$##' | LC_ALL=C sort)" ] \
  || { diff <(volume_listing | sed 's#^\./##') <(tar -tf "$work/volume.tar" | sed 's#/$##' | LC_ALL=C sort) >&2; fail "the restore Job and from-dump lay the dump out differently"; }
# The copy's own paths and port; everything else is the dump's app.ini.
sed -i -e "s#$live#$copy#g" -e "s#^HTTP_PORT *=.*#HTTP_PORT = $copy_port#" -e "s#^ROOT_URL *=.*#ROOT_URL = http://127.0.0.1:$copy_port/#" \
  "$copy/gitea/conf/app.ini"
mkdir -p "$copy/tmp"
start "$copy" "$copy_port" "$work/copy.log"
same() { # WHAT PATH YQ: the same answer from both forges
  local live_answer copy_answer
  live_answer="$(api "$live_port" GET "$2" | yq -p json -o json -I0 "$3")"
  copy_answer="$(api "$copy_port" GET "$2" | yq -p json -o json -I0 "$3")" || fail "$1: not in the copy"
  [ "$live_answer" = "$copy_answer" ] || fail "$1: live $live_answer, copy $copy_answer"
  echo "    $1: $copy_answer"
}
same "accounts" '/admin/users?limit=50' '[.[] | .login] | sort'
same "organizations" '/admin/orgs?limit=50' '[.[] | .username] | sort'
same "repositories" '/repos/search?limit=50' '[.data[] | .full_name] | sort'
same "main of acme/demo" /repos/acme/demo/branches/main '.commit.id'
same "branches" /repos/acme/demo/branches '[.[] | .name] | sort'
same "pull requests" '/repos/acme/demo/pulls?state=all' '[.[] | .title + " " + .head.ref]'
same "issues" '/repos/acme/demo/issues?state=all&type=issues' '[.[] | .title]'
same "runners" /admin/actions/runners '[.[] | .name + " " + .uuid] | sort'
same "packages" /packages/acme '[.[] | .type + " " + .name + " " + .version]'
curl -fsS -u "forge-admin:$admin_password" -o "$work/tool.back" \
  "http://127.0.0.1:$copy_port/api/packages/acme/generic/tool/1.0.0/tool.bin" || fail "the package's file is not in the copy"
cmp -s "$work/tool.back" "$work/tool.bin" || fail "the package's file differs in the copy"
echo "    the package's file: the same"

echo "==> 4. A dump taken while CI creates a task"
# The steps and output (and, from Forgejo 17, a step summary) of a task the export lacks, added to
# the real export as a dump that read action_task before the task was created holds them.
python3 -B - "$work/forgejo-forgejo.tar" "$work/busy.tar" "$root/scripts/forge" <<'PY'
import io, sqlite3, sys, tarfile
source, target, scripts = sys.argv[1:]
sys.path.insert(0, scripts)
from restore_layout import unistr  # noqa: E402
with tarfile.open(source) as tar:
    sql = tar.extractfile("forgejo-db.sql").read().decode()
con = sqlite3.connect(":memory:")
con.create_function("unistr", 1, unistr, deterministic=True)
con.executescript(sql)
lost = (con.execute("SELECT max(id) FROM action_task").fetchone()[0] or 0) + 1
step = (con.execute("SELECT max(id) FROM action_task_step").fetchone()[0] or 0) + 1
repo = con.execute("SELECT min(id) FROM repository").fetchone()[0]
extra = (f"INSERT INTO `action_task_step` (`id`, `name`, `task_id`, `index`, `repo_id`, `status`) VALUES ({step}, 'Set up job', {lost}, 0, {repo}, 1);\n"
         f"INSERT INTO `action_task_step` (`id`, `name`, `task_id`, `index`, `repo_id`, `status`) VALUES ({step + 1}, 'Build', {lost}, 1, {repo}, 1);\n"
         f"INSERT INTO `action_task_output` (`task_id`, `output_key`, `output_value`) VALUES ({lost}, 'digest', 'sha256:0');\n")
if con.execute("SELECT count(*) FROM sqlite_master WHERE name = 'action_task_step_summary'").fetchone()[0]:
    extra += (f"INSERT INTO `action_task_step_summary` (`step_id`, `task_id`, `repo_id`, `content`) "
              f"VALUES ({step}, {lost}, {repo}, 'summary');\n")
con.executescript(extra)
# What CreateTaskForRunner does next: a task, then its steps, in one transaction.
try:
    with con:
        task = con.execute("INSERT INTO action_task (job_id, status) VALUES (1, 5)").lastrowid
        con.execute("INSERT INTO action_task_step (name, task_id, `index`, repo_id, status) VALUES ('Set up job', ?, 0, ?, 5)", (task, repo))
    sys.exit(f"FAIL: the busy export imported as is does not reproduce the failure (task {task})")
except sqlite3.IntegrityError as error:
    if "action_task_step.task_id" not in str(error):
        sys.exit(f"FAIL: unexpected failure: {error}")
    print(f"    imported as is: task {task} reuses the lost id {lost}: {error}")
with tarfile.open(source) as src, tarfile.open(target, "w") as dst:
    for member in src:
        if member.name == "forgejo-db.sql":
            data = (sql + extra).encode()
            member.size = len(data)
            dst.addfile(member, io.BytesIO(data))
        else:
            dst.addfile(member, src.extractfile(member) if member.isfile() else None)
with open(target + ".lost", "w") as f:
    f.write(str(lost))
PY
mkdir "$work/busy"
FORGEJO_DATA_ROOT="$live" PYTHONDONTWRITEBYTECODE=1 python3 "$root/scripts/forge/restore_layout.py" "$work/busy.tar" "$work/busy" > "$work/busy.out" \
  || { cat "$work/busy.out" >&2; fail "restore_layout.py refuses a dump taken while CI creates a task"; }
sed 's/^/    /' "$work/busy.out"
grep -q '^Deleted 2 rows of action_task_step whose action_task is not in the dump$' "$work/busy.out" || fail "the orphaned steps were not deleted"
grep -q '^Deleted 1 rows of action_task_output whose action_task is not in the dump$' "$work/busy.out" || fail "the orphaned output was not deleted"
busy_db="$(find "$work/busy" -name forgejo.db -print -quit)"
python3 - "$busy_db" "$(cat "$work/busy.tar.lost")" <<'PY' || fail "a new task fails on the restored database"
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
for table in ("action_task_step", "action_task_output", "action_task_step_summary"):
    if con.execute("SELECT count(*) FROM sqlite_master WHERE name = ?", (table,)).fetchone()[0]:
        left = con.execute(f"SELECT count(*) FROM {table} WHERE task_id NOT IN (SELECT id FROM action_task)").fetchone()[0]
        if left:
            sys.exit(f"FAIL: {left} orphaned rows left in {table}")
lost = int(sys.argv[2])
repo = con.execute("SELECT min(id) FROM repository").fetchone()[0]
with con:
    task = con.execute("INSERT INTO action_task (job_id, status) VALUES (1, 5)").lastrowid
    con.execute("INSERT INTO action_task_step (name, task_id, `index`, repo_id, status) VALUES ('Set up job', ?, 0, ?, 5)", (task, repo))
    con.execute("INSERT INTO action_task_step (name, task_id, `index`, repo_id, status) VALUES ('Build', ?, 1, ?, 5)", (task, repo))
if task <= lost:
    sys.exit(f"FAIL: the new task takes id {task}, the lost task's or below ({lost})")
print(f"    restored: a new task takes id {task}, above the lost {lost}, and its steps insert")
PY

echo "OK: Forgejo $version's backup command gives a dump that restores whole"
