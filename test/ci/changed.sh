#!/usr/bin/env bash
# Test of scripts/ci/changed.sh on a throwaway repository: a change inside the given paths runs the
# job, a change outside them skips it, and an unknown base runs it.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

cd "$work"
git init -q -b main .
git config user.email ci@example.com
git config user.name ci
mkdir -p images/tool docs
echo a > images/tool/Dockerfile
echo a > docs/readme.md
git add . && git commit -q -m base
base=$(git rev-parse HEAD)

outcome() { # BASE PATH... -> the output `run`
  : > "$work/output"
  GITHUB_OUTPUT="$work/output" bash "$root/scripts/ci/changed.sh" "$@" > /dev/null
  sed -n 's/^run=//p' "$work/output"
}

echo b > docs/readme.md && git commit -q -am docs
[[ "$(outcome "$base" images/tool)" == false ]] || fail "a change outside the paths runs the job"
echo b > images/tool/Dockerfile && git commit -q -am image
[[ "$(outcome "$base" images/tool scripts)" == true ]] || fail "a change inside the paths skips the job"
[[ "$(outcome 0000000000000000000000000000000000000000 images/tool)" == true ]] || fail "a new branch skips the job"
[[ "$(outcome "" images/tool)" == true ]] || fail "no base skips the job"
[[ "$(outcome 1234567890123456789012345678901234567890 images/tool)" == true ]] || fail "an unknown base skips the job"
echo "OK: scripts/ci/changed.sh"
