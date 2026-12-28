#!/usr/bin/env bash
# Runs the command's tests (test/technocomplex/*.sh but this one) in parallel, each with its own
# work directory and fake APIs on ports of its own, then prints each one's output in turn, with its
# duration. Fails when any test fails, and names them. Interrupted, it stops the tests it started.
# The CI job runs this; one test still runs on its own: test/technocomplex/<name>.sh.
#
# Usage: test/technocomplex/all.sh [NAME...]   (default: every test)
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)

if [ "$#" -eq 0 ]; then
  for f in "$here"/*.sh; do
    [ "$(basename "$f")" = all.sh ] || set -- "$@" "$(basename "$f" .sh)"
  done
fi
# Every name checked before any test starts.
declare -A seen
for name in "$@"; do
  case $name in all | */* | '') echo "not a test: '$name'" >&2; exit 2 ;; esac
  [ -f "$here/$name.sh" ] || { echo "no test $name" >&2; exit 2; }
  [ -z "${seen[$name]:-}" ] || { echo "$name given twice" >&2; exit 2; }
  seen[$name]=1
done

logs=$(mktemp -d)
declare -A pids
# Each test in a session of its own (setsid), so that stopping it stops its fake servers too.
stop() {
  for pid in "${pids[@]}"; do kill -TERM -- "-$pid" 2>/dev/null; done
  wait
}
trap 'stop; rm -rf "$logs"; exit 130' INT TERM
trap 'rm -rf "$logs"' EXIT

for name in "$@"; do
  # shellcheck disable=SC2016 # expanded by the inner bash
  setsid bash -c 'start=$(date +%s); bash "$1" >"$2.log" 2>&1; status=$?
    echo "$(($(date +%s) - start))" >"$2.seconds"; exit "$status"' _ "$here/$name.sh" "$logs/$name" &
  pids[$name]=$!
done

failed=()
for name in "$@"; do
  wait "${pids[$name]}"
  status=$?
  echo "::group::$name ($(cat "$logs/$name.seconds" 2>/dev/null || echo '?') s, exit $status)"
  cat "$logs/$name.log"
  echo "::endgroup::"
  [ "$status" -eq 0 ] || failed+=("$name")
done

if [ "${#failed[@]}" -gt 0 ]; then
  for name in "${failed[@]}"; do
    echo "::error::test/technocomplex/$name.sh failed; its last lines:"
    tail -n 20 "$logs/$name.log"
  done
  exit 1
fi
echo "OK: $*"
