#!/usr/bin/env bash
# Publishes an image of images/ to the forge's container registry, from a job of the `images`
# workflow (docs/forge.md#the-tools-image), with no stored secret: the job's OpenID Connect token,
# which Forgejo issues to every job that asks (`enable-openid-connect`), is the registry login. The
# forge accepts it for the Authorized Integration of the `release` account only when its claims
# match that integration's rules: this repository, this workflow, the default branch or a version
# tag. A job of any other branch, workflow or pull request gets a token that the registry refuses.
#
# Usage: scripts/ci/publish-image.sh DIR [TAG]
#   DIR   a directory of images/ with a Dockerfile and a VERSION; the image is named after it
#   TAG   the tag to publish (default: the content of DIR/VERSION)
#
# Environment:
#   REGISTRY                 the forge's host (its registry), for example forge.example.com
#   REGISTRY_OWNER           the organization the image belongs to
#   PUBLISH_AUDIENCE         the audience of the Authorized Integration (the repository's Actions
#                            variable FORGE_PUBLISH_AUDIENCE, written by technocomplex forge-accounts)
#   ACTIONS_ID_TOKEN_REQUEST_URL, ACTIONS_ID_TOKEN_REQUEST_TOKEN
#                            set by the runner when the job has enable-openid-connect
#
# A tag already in the registry is never pushed again (a published version is never rebuilt): it
# is reported and left as it is.
set -euo pipefail

fail() {
  echo "::error::$*" >&2
  exit 1
}
if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then fail "usage: $0 DIR [TAG]"; fi
dir=${1%/}
[ -f "$dir/Dockerfile" ] || fail "$dir has no Dockerfile"
name=$(basename "$dir")
tag=${2:-}
if [ -z "$tag" ]; then
  [ -f "$dir/VERSION" ] || fail "$dir has no VERSION"
  tag=$(tr -d '[:space:]' <"$dir/VERSION")
fi
[[ $tag =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || fail "$tag is not an image tag"
[[ ${REGISTRY:-} =~ ^[a-z0-9.-]+(:[0-9]+)?$ ]] || fail "REGISTRY is not a host name"
owner=$(tr '[:upper:]' '[:lower:]' <<<"${REGISTRY_OWNER:-}")
[[ $owner =~ ^[a-z0-9][a-z0-9._-]*$ ]] || fail "REGISTRY_OWNER is not an organization name"
[ -n "${PUBLISH_AUDIENCE:-}" ] \
  || fail "the repository has no Actions variable FORGE_PUBLISH_AUDIENCE: run technocomplex forge-accounts (docs/forge.md#the-tools-image)"
if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
  fail "no OpenID Connect token for this job: it needs enable-openid-connect: true"
fi
image=$REGISTRY/$owner/$name:$tag

export DOCKER_CONFIG
DOCKER_CONFIG=$(mktemp -d)
trap 'rm -rf "$DOCKER_CONFIG"' EXIT
# Logs in with a new token of the job, for the integration's audience: before the check, and again
# before the push, since a token lasts an hour (Forgejo's default) and a build may last longer. The
# token stays in memory and the masked log; the registry reads it from the password and ignores
# the user name.
login() {
  local jwt
  jwt=$(curl -fsS --retry 3 -G -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
    --data-urlencode "audience=$PUBLISH_AUDIENCE" "$ACTIONS_ID_TOKEN_REQUEST_URL" | jq -r '.value // empty') \
    || fail "Forgejo issued no OpenID Connect token"
  [ -n "$jwt" ] || fail "Forgejo issued no OpenID Connect token"
  echo "::add-mask::$jwt"
  printf '%s' "$jwt" | docker login "$REGISTRY" --username release --password-stdin >/dev/null \
    || fail "the forge's registry refused the job's token: are this repository, workflow and ref those of the Authorized Integration (docs/forge.md#the-tools-image)?"
}
login

# Built only when the registry says the tag does not exist: any other error (the registry down, a
# refused login) stops here, rather than push again over a version that may be published.
if answer=$(docker manifest inspect "$image" 2>&1); then
  echo "$image is already published: a published version is never rebuilt."
  exit 0
elif ! grep -qiE 'no such manifest|manifest unknown' <<<"$answer"; then
  fail "cannot tell whether $image is published: $(head -c 300 <<<"$answer")"
fi
echo "==> Build $image"
docker build --file "$dir/Dockerfile" --tag "$image" .
if [ -x "$dir/smoke-test.sh" ]; then
  echo "==> Smoke test of $image"
  "$dir/smoke-test.sh" "$image"
fi
echo "==> Push $image"
login
docker push "$image"
docker logout "$REGISTRY" >/dev/null
echo "Published $image"
