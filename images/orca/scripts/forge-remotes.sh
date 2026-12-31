#!/usr/bin/env bash
#
# Move the `origin` remote of repositories registered in Orca to the self-hosted
# forge, over HTTPS (the token comes from the credential helper, no SSH key).
#
#   orca-forge-remotes [--apply] <forge-org> <repo-dir>...
#
# Run it INSIDE the orca container, from a terminal in Orca (the image ships it as
# `orca-forge-remotes`), once the forge
# is configured: it reads the forge's URL from /run/orca-forge/url, and checks
# with `git ls-remote` that each repository answers on the forge, with the
# container's token and trust, before touching its remote.
#
# Without --apply it only prints what it would do. Each repository keeps its
# name: <dir>/ → <forge-url>/<forge-org>/<basename of dir>.git. Worktrees share
# their repository's remotes, so they follow. The old URL is printed, to undo by
# hand with `git -C <dir> remote set-url origin <old-url>`.
#
# Example (the projects Orca registered, organization example-org):
#   orca-forge-remotes example-org /srv/orca/projects/{project-a,project-b}
#   orca-forge-remotes --apply example-org /srv/orca/projects/{project-a,project-b}

set -euo pipefail

apply=""
if [ "${1:-}" = "--apply" ]; then apply=1; shift; fi
[ $# -ge 2 ] || { sed -n '3,21p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
org=$1; shift
[[ $org =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "not an organization name: $org" >&2; exit 2; }

url_file="${ORCA_FORGE_RUN_DIR:-/run/orca-forge}/url"
[ -r "$url_file" ] || { echo "no $url_file: run this inside the orca container, with the forge configured" >&2; exit 1; }
forge=$(cat "$url_file")

status=0
for dir in "$@"; do
  dir=${dir%/}
  name=$(basename "$dir")
  if ! old=$(git -C "$dir" remote get-url origin 2>/dev/null); then
    echo "SKIP  $dir: not a git repository with an origin remote" >&2; status=1; continue
  fi
  new="${forge}/${org}/${name}.git"
  if [ "$old" = "$new" ]; then
    echo "OK    $dir: already $new"; continue
  fi
  if ! GIT_TERMINAL_PROMPT=0 git ls-remote --heads "$new" >/dev/null 2>&1; then
    echo "FAIL  $dir: $new does not answer (repository missing, no access, or TLS): left on $old" >&2
    status=1; continue
  fi
  if [ -n "$apply" ]; then
    git -C "$dir" remote set-url origin "$new"
    # Fetch so origin/* resolves on the forge. No --prune: a branch that exists only
    # on the old remote keeps its origin/* ref (and worktrees their upstream).
    git -C "$dir" fetch --quiet origin || echo "WARN  $dir: fetch from $new failed" >&2
    echo "MOVED $dir: $old → $new"
  else
    echo "WOULD $dir: $old → $new"
  fi
done
[ -n "$apply" ] || echo "(dry run: add --apply to change the remotes)"
exit "$status"
