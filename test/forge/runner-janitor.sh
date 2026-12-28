#!/usr/bin/env bash
# Test of the warm runners' janitor (charts/forgejo-runner/files/janitor.sh), one pass against a
# stub `docker` that records its calls (docs/forge.md#tests). Checks that the janitor:
#   - removes the containers older than MAX_AGE_SECONDS, and only those;
#   - removes the files of the runner's /tmp older than that, and only those;
#   - prunes images, volumes and build cache once the daemon holds more than PRUNE_ABOVE_GB, and
#     only while no container runs;
#   - prunes nothing below the bound.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/tmp"
# The stub daemon: two containers, `old` created two days ago and `new` a minute ago; `docker ps -q`
# (running containers) prints RUNNING; `docker system df` prints SIZES.
cat > "$work/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$DOCKER_LOG"
case "$1 ${2:-}" in
  "ps -aq") printf 'old\nnew\n' ;;
  "ps -q") printf '%s' "${RUNNING:-}" ;;
  "inspect -f")
    case $4 in
      old) date -u -d '2 days ago' +%Y-%m-%dT%H:%M:%S.123456789Z ;;
      new) date -u -d '1 minute ago' +%Y-%m-%dT%H:%M:%S.123456789Z ;;
    esac ;;
  "system df") printf '%s\n' $SIZES ;;
esac
STUB
chmod +x "$work/bin/docker"

run() { # SIZES RUNNING: one pass of the janitor
  : > "$work/docker.log"
  PATH="$work/bin:$PATH" DOCKER_LOG="$work/docker.log" SIZES="$1" RUNNING="$2" JANITOR_ONCE=1 \
    MAX_AGE_SECONDS=10800 PRUNE_ABOVE_GB=30 INTERVAL_SECONDS=1 SCRATCH="$work/tmp" \
    sh "$root/charts/forgejo-runner/files/janitor.sh" > "$work/out" 2>&1 || { cat "$work/out"; fail "the janitor failed"; }
}

echo "==> Leftovers of jobs, the daemon below its bound"
mkdir "$work/tmp/old-dir" "$work/tmp/new-dir"
touch -d '5 hours ago' "$work/tmp/old-dir"
touch "$work/tmp/new-dir"
run "12.5GB 0B 1.2GB 800MB" ""
grep -qx 'rm -f old' "$work/docker.log" || fail "the container older than the longest job is kept"
grep -q 'rm -f new' "$work/docker.log" && fail "a container of a running job is removed"
grep -qx 'network prune -f --filter until=10800s' "$work/docker.log" || fail "old networks are not pruned"
[[ ! -e "$work/tmp/old-dir" ]] || fail "an old file of /tmp is kept"
[[ -e "$work/tmp/new-dir" ]] || fail "a file of a running job in /tmp is removed"
grep -q 'image prune' "$work/docker.log" && fail "images are pruned below the bound"

echo "==> Above the bound, while a container runs"
run "25GB 1.5GB 3.1GB 2000MB" "abc"
grep -q 'image prune' "$work/docker.log" && fail "images are pruned while a container runs"
grep -q 'next pass' "$work/out" || fail "the janitor does not say it waits"

echo "==> Above the bound, nothing running"
run "25GB 1.5GB 3.1GB 2000MB" ""
for what in 'image prune -af' 'builder prune -af' 'volume prune -af'; do
  grep -qx "$what" "$work/docker.log" || fail "above the bound, no '$what'"
done

echo "OK: the janitor bounds what a warm runner keeps"
