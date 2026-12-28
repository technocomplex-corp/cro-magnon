#!/usr/bin/env bash
# Test of scripts/ci/npm-ci-cached.sh with a stub npm: the tools image's copy is used when its lock
# file is the project's, a second job finds the copy the first one installed, a new lock file is
# installed, only the last KEEP lock files are kept, and the copies are read-only.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# The stub writes node_modules/marker with the lock file's content, and counts its calls.
mkdir "$work/bin"
cat > "$work/bin/npm" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[ "$1" = ci ] && [ "$2" = --prefix ] || exit 1
echo call >> "$NPM_CALLS"
mkdir -p "$3/node_modules"
cp "$3/package-lock.json" "$3/node_modules/marker"
STUB
chmod +x "$work/bin/npm"
export PATH="$work/bin:$PATH" NPM_CALLS="$work/calls" CACHE="$work/cache" KEEP=2
: > "$NPM_CALLS"
calls() { wc -l < "$NPM_CALLS" | tr -d ' '; }

project() { # NAME LOCK: a fresh checkout of a project
  rm -rf "${work:?}/$1"
  mkdir -p "$work/$1"
  echo '{"name":"p"}' > "$work/$1/package.json"
  echo "$2" > "$work/$1/package-lock.json"
}
run() { bash "$root/scripts/ci/npm-ci-cached.sh" "$@" > /dev/null; }

project prebuilt lock-a
mkdir "$work/prebuilt/node_modules" && echo prebuilt > "$work/prebuilt/node_modules/marker"

project p lock-a
run "$work/p" "$work/prebuilt"
[[ "$(cat "$work/p/node_modules/marker")" == prebuilt && "$(calls)" == 0 ]] \
  || fail "the prebuilt copy of the same lock file is not used"

project p lock-b
run "$work/p" "$work/prebuilt"
[[ "$(cat "$work/p/node_modules/marker")" == lock-b && "$(calls)" == 1 ]] \
  || fail "another lock file is not installed"
[ -L "$work/p/node_modules" ] || fail "node_modules is not a link to the cache"
# Root writes through any mode (the `docker` label's job container): checked as another user only.
if [ "$(id -u)" != 0 ] && (echo x > "$work/p/node_modules/marker") 2>/dev/null; then
  fail "the cached copy is writable"
fi
[ -z "$(find "$work/p/node_modules/" -perm /222)" ] || fail "the cached copy has writable files"

project p lock-b
run "$work/p"
[[ "$(cat "$work/p/node_modules/marker")" == lock-b && "$(calls)" == 1 ]] \
  || fail "a second job installs the same lock file again"

sleep 1
project p lock-c && run "$work/p"
sleep 1
project p lock-d && run "$work/p"
[[ "$(find "$CACHE" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" == 2 ]] \
  || fail "more than KEEP lock files are kept"
project p lock-b && run "$work/p"
[[ "$(calls)" == 4 ]] || fail "the oldest lock file is still kept"

# A copy left without node_modules is installed again.
project p lock-f
key=$(cat "$work/p/package.json" "$work/p/package-lock.json" | sha256sum | cut -d' ' -f1)
mkdir -p "$CACHE/$key" && echo partial > "$CACHE/$key/package.json"
run "$work/p"
[[ "$(cat "$work/p/node_modules/marker")" == lock-f ]] || fail "a copy without node_modules is linked"

project p lock-e
mkdir "$work/p/node_modules"
if run "$work/p" 2>/dev/null; then fail "an existing node_modules is replaced"; fi
echo "OK: scripts/ci/npm-ci-cached.sh"
