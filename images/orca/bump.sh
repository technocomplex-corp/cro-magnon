#!/usr/bin/env bash
# Pins a new Orca or Claude Code release in images/orca/Dockerfile: its version and the SHA-256 of
# each architecture's download, as the publisher lists them. The build checks them and fails on a
# mismatch (images/orca/README.md, "Bump Orca or Claude Code").
#
#   images/orca/bump.sh orca [vX.Y.Z]          # Orca's latest release, or the given one
#   images/orca/bump.sh claude-code [X.Y.Z]    # Claude Code's latest stable release, or the given one
#
# Orca's digests come from GitHub's release assets (GitHub's API, without a token: its rate limit is
# enough for a few calls); Claude Code's from the release manifest of Anthropic's release bucket.
# Needs bash, curl, jq and sed. It changes nothing but the Dockerfile's ARG lines.
set -euo pipefail

dockerfile="$(cd "$(dirname "$0")" && pwd)/Dockerfile"
fail() { echo "error: $*" >&2; exit 1; }
command -v jq >/dev/null || fail "jq is required"
if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then fail "usage: $0 orca|claude-code [VERSION]"; fi

set_arg() { # NAME VALUE: the ARG's default, which must be on a line of its own
  grep -qE "^ARG $1=" "$dockerfile" || fail "no ARG $1 in $dockerfile"
  sed -i -E "s|^ARG $1=.*$|ARG $1=\"$2\"|" "$dockerfile"
  grep -qxF "ARG $1=\"$2\"" "$dockerfile" || fail "ARG $1 was not updated"
}
check_sha() { [[ $1 =~ ^[0-9a-f]{64}$ ]] || fail "not a SHA-256: '$1'"; }

case $1 in
  orca)
    api=https://api.github.com/repos/stablyai/orca/releases
    if [ -n "${2:-}" ]; then release=$(curl -fsSL "$api/tags/$2"); else release=$(curl -fsSL "$api/latest"); fi
    version=$(jq -r .tag_name <<<"$release")
    [[ $version =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "not an Orca release: '$version'"
    digest() { jq -r --arg name "$1" '.assets[] | select(.name == $name) | .digest // ""' <<<"$release" | sed 's/^sha256://'; }
    amd64=$(digest orca-linux.AppImage)
    arm64=$(digest orca-linux-arm64.AppImage)
    check_sha "$amd64"
    check_sha "$arm64"
    set_arg ORCA_VERSION "$version"
    set_arg ORCA_APPIMAGE_SHA256_AMD64 "$amd64"
    set_arg ORCA_APPIMAGE_SHA256_ARM64 "$arm64"
    echo "Pinned Orca $version" ;;
  claude-code)
    bucket=https://storage.googleapis.com/claude-code-dist-86c565f3-f756-42ad-8dfa-d59b1c096819/claude-code-releases
    version=${2:-$(curl -fsSL "$bucket/stable")}
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "not a Claude Code version: '$version'"
    manifest=$(curl -fsSL "$bucket/$version/manifest.json")
    [ "$(jq -r .version <<<"$manifest")" = "$version" ] || fail "the manifest is not for $version"
    amd64=$(jq -r '.platforms["linux-x64"].checksum' <<<"$manifest")
    arm64=$(jq -r '.platforms["linux-arm64"].checksum' <<<"$manifest")
    check_sha "$amd64"
    check_sha "$arm64"
    set_arg CLAUDE_CODE_VERSION "$version"
    set_arg CLAUDE_CODE_SHA256_AMD64 "$amd64"
    set_arg CLAUDE_CODE_SHA256_ARM64 "$arm64"
    echo "Pinned Claude Code $version" ;;
  *) fail "usage: $0 orca|claude-code [VERSION]" ;;
esac
echo "  linux amd64 $amd64"
echo "  linux arm64 $arm64"
