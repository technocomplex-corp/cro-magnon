#!/usr/bin/env bash
# Pins a new Orca release in images/orca/Dockerfile: its version and the SHA-256 of each
# architecture's Orca Server tarball, from that release's own checksum file,
# orca-server-sha256sums.txt. The build checks them and fails on a mismatch (images/orca/README.md,
# "Bump Orca").
#
#   images/orca/bump.sh orca [vX.Y.Z]          # Orca's latest release, or the given one
#
# The latest release's tag comes from GitHub's API (without a token: its rate limit is enough for
# one call). No agent is pinned here: the console installs them on demand (docs/dev.md#agents).
# Needs bash, curl, jq and sed. It changes nothing but the Dockerfile's ARG lines.
set -euo pipefail

dockerfile="$(cd "$(dirname "$0")" && pwd)/Dockerfile"
fail() { echo "error: $*" >&2; exit 1; }
command -v jq >/dev/null || fail "jq is required"
if [ "$#" -lt 1 ] || [ "$#" -gt 2 ] || [ "$1" != orca ]; then fail "usage: $0 orca [VERSION]"; fi

set_arg() { # NAME VALUE: the ARG's default, which must be on a line of its own
  grep -qE "^ARG $1=" "$dockerfile" || fail "no ARG $1 in $dockerfile"
  sed -i -E "s|^ARG $1=.*$|ARG $1=\"$2\"|" "$dockerfile"
  grep -qxF "ARG $1=\"$2\"" "$dockerfile" || fail "ARG $1 was not updated"
}
check_sha() { [[ $1 =~ ^[0-9a-f]{64}$ ]] || fail "not a SHA-256: '$1'"; }

version=${2:-$(curl -fsSL https://api.github.com/repos/stablyai/orca/releases/latest | jq -r .tag_name)}
[[ $version =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "not an Orca release: '$version'"
sums=$(curl -fsSL "https://github.com/stablyai/orca/releases/download/$version/orca-server-sha256sums.txt") \
  || fail "no orca-server-sha256sums.txt in Orca $version (no Orca Server package?)"
digest() { # FILE: its SHA-256 in the checksum file, exactly one line
  local lines
  lines=$(awk -v f="$1" '{ name = $2; sub(/^\*/, "", name) } name == f { print $1 }' <<<"$sums")
  [ "$(grep -c . <<<"$lines")" = 1 ] || fail "orca-server-sha256sums.txt of $version has no single line for $1"
  printf '%s' "$lines"
}
amd64=$(digest orca-server-linux-x64.tar.gz)
arm64=$(digest orca-server-linux-arm64.tar.gz)
check_sha "$amd64"
check_sha "$arm64"
set_arg ORCA_VERSION "$version"
set_arg ORCA_SERVER_SHA256_AMD64 "$amd64"
set_arg ORCA_SERVER_SHA256_ARM64 "$arm64"
echo "Pinned Orca $version (Orca Server)"
echo "  linux amd64 $amd64"
echo "  linux arm64 $arm64"
