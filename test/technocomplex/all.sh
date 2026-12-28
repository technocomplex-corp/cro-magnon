#!/usr/bin/env bash
# Runs the command's tests (test/technocomplex/*.sh but this one) in parallel, each with its own
# work directory and fake APIs on ports of its own, then prints each one's output in turn, with its
# duration. Fails when any test fails, and names them. The CI job runs this; one test still runs on
# its own: test/technocomplex/<name>.sh.
#
# Usage: test/technocomplex/all.sh [NAME...]   (default: every test)
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
logs=$(mktemp -d)
trap 'rm -rf "$logs"' EXIT

if [ "$#" -eq 0 ]; then
  for f in "$here"/*.sh; do
    [ "$(basename "$f")" = all.sh ] || set -- "$@" "$(basename "$f" .sh)"
  done
fi

declare -A pids
for name in "$@"; do
  [ -f "$here/$name.sh" ] || { echo "no test $name" >&2; exit 2; }
  (
    start=$(date +%s)
    bash "$here/$name.sh" >"$logs/$name.log" 2>&1
    status=$?
    echo "$(($(date +%s) - start))" >"$logs/$name.seconds"
    exit "$status"
  ) &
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
