#!/usr/bin/env bash
# Gives the npm project DIR the node_modules of its package.json and package-lock.json, as
# `npm ci --ignore-scripts` would, without installing anything when possible. In the order tried:
#   1. PREBUILT, the same project already installed (the tools image's /opt/presets/commitlint,
#      label `host`), when its package.json and package-lock.json are those of DIR;
#   2. the copy that an earlier job of the same warm runner installed in the cache (its HOME, kept
#      for the life of the pod; label `host`), under the SHA-256 of both files;
#   3. otherwise `npm ci --ignore-scripts`, kept in the cache for the next job (the last KEEP
#      lock files, 3 by default).
# DIR/node_modules is then a symbolic link to that copy, read-only against an accidental write. A
# job on the same runner could still change it on purpose, as it could change the actions the
# runner keeps in the same HOME or the images of its Docker daemon: the risk of the warm runners
# that docs/product-spec.md accepts (only the forge's own repositories run there). A fresh pod or
# a job container keeps nothing, and takes the third way each time.
#
# Usage: scripts/ci/npm-ci-cached.sh DIR [PREBUILT]
#   CACHE  the cache directory (default ~/.cache/factory-ci/npm)
set -euo pipefail

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then echo "usage: $0 DIR [PREBUILT]" >&2; exit 2; fi
dir=${1%/}
prebuilt=${2:-}
cache=${CACHE:-$HOME/.cache/factory-ci/npm}
keep=${KEEP:-3}

if [ ! -f "$dir/package.json" ] || [ ! -f "$dir/package-lock.json" ]; then
  echo "$dir has no package.json and package-lock.json" >&2
  exit 2
fi
if [ -e "$dir/node_modules" ] || [ -L "$dir/node_modules" ]; then
  echo "$dir/node_modules exists already" >&2
  exit 2
fi

if [ -n "$prebuilt" ] && [ -d "$prebuilt/node_modules" ] \
  && cmp -s "$dir/package.json" "$prebuilt/package.json" \
  && cmp -s "$dir/package-lock.json" "$prebuilt/package-lock.json"; then
  ln -s "$prebuilt/node_modules" "$dir/node_modules"
  echo "$dir: the node_modules of $prebuilt (same package.json and lock file)"
  exit 0
fi

key=$(cat "$dir/package.json" "$dir/package-lock.json" | sha256sum | cut -d' ' -f1)
copy="$cache/$key"
if [ -d "$copy/node_modules" ]; then
  touch "$copy"
  ln -s "$copy/node_modules" "$dir/node_modules"
  echo "$dir: the node_modules kept by an earlier job ($copy)"
  exit 0
fi

# Installed apart, then moved in place in one rename, so that a job stopped halfway leaves no
# partial copy behind.
if ! mkdir -p "$cache" 2>/dev/null || [ ! -w "$cache" ]; then
  npm ci --prefix "$dir" --ignore-scripts --no-audit --no-fund
  exit 0
fi
# What a job killed halfway left.
find "$cache" -mindepth 1 -maxdepth 1 -name '.install.*' -mmin +60 -exec chmod -R u+w {} + \
  -exec rm -rf {} + 2>/dev/null || true
work=$(mktemp -d "$cache/.install.XXXXXX")
trap '[ ! -e "$work" ] || { chmod -R u+w "$work"; rm -rf "$work"; }' EXIT
cp "$dir/package.json" "$dir/package-lock.json" "$work/"
npm ci --prefix "$work" --ignore-scripts --no-audit --no-fund
chmod -R a-w "$work/node_modules"
# A directory left at that key without node_modules (an eviction cut short) is replaced.
if [ -e "$copy" ]; then
  chmod -R u+w "$copy" && rm -rf "$copy"
fi
mv -T "$work" "$copy"
ln -s "$copy/node_modules" "$dir/node_modules"
echo "$dir: installed, and kept for the next jobs ($copy)"

# Only the last $keep lock files; at best effort, the install is done.
find "$cache" -mindepth 1 -maxdepth 1 -type d ! -name '.install.*' -printf '%T@ %p\n' \
  | sort -rn | tail -n +"$((keep + 1))" | cut -d' ' -f2- | while read -r old; do
    { chmod -R u+w "$old" && rm -rf "$old"; } || echo "could not remove $old" >&2
  done || true
