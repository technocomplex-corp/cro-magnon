#!/usr/bin/env bash
# Tells a job of the forge's CI whether the change under test touches any of the given paths, as
# the output `run` (true or false) of its step: the commits of the pull request since BASE (its
# base commit), or of the push since BASE (the commit before it). Without a BASE the job can use
# (none, all zeros on a new branch, or a commit missing from the checkout), it says true. A job
# that runs only for some paths keeps its name and succeeds at once otherwise, since branch
# protections may require it.
#
# Usage: scripts/ci/changed.sh BASE PATH...   (needs the history: checkout with fetch-depth 0)
set -euo pipefail

[ "$#" -ge 2 ] || { echo "usage: $0 BASE PATH..." >&2; exit 2; }
base=$1
shift
run=true
if [[ "$base" =~ ^[0-9a-f]{40}$ && "$base" != 0000000000000000000000000000000000000000 ]] \
  && git cat-file -e "$base^{commit}" 2>/dev/null; then
  if [ -z "$(git diff --name-only "$base"...HEAD -- "$@")" ]; then
    run=false
  fi
fi
if [ "$run" = true ]; then
  echo "This change touches $*, or its base is unknown: the job runs."
else
  echo "This change touches none of $*: nothing to do."
fi
[ -z "${GITHUB_OUTPUT:-}" ] || echo "run=$run" >>"$GITHUB_OUTPUT"
