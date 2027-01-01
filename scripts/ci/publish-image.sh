#!/usr/bin/env bash
# Publishes an image of images/ to the forge's container registry, from a job of the `images`
# workflow (docs/forge.md#the-tools-image), with no stored secret: the job's OpenID Connect token,
# which Forgejo issues to every job that asks (`enable-openid-connect`), is the registry login. The
# forge accepts it for the Authorized Integration of the `release` account only when its claims
# match that integration's rules: this repository, this workflow, the default branch or a version
# tag. A job of any other branch, workflow or pull request gets a token that the registry refuses.
#
# Everything goes to Forgejo through FORGE_URL, its Service in the cluster (the runner's own
# address, `github.server_url`), never through the forge's public address, which an instance may
# put behind a login page (Cloudflare Access) and a proxy that limits uploads (#141):
#   - the ID token: the runner names it on the public address (Forgejo's ROOT_URL); the same path
#     is asked of FORGE_URL;
#   - the registry's token: asked of FORGE_URL/v2/token with the ID token, then given to Docker as
#     a ready token (`registrytoken`), since Forgejo's challenge would send Docker to the public
#     address for it;
#   - the push: to the registry at FORGE_URL's host, in clear HTTP inside the cluster (the runner's
#     Docker daemon allows it for that host, charts/forgejo-runner). The package is the
#     organization's, whatever the host: the cluster pulls it as <forge domain>/<org>/<name>.
#
# Usage: scripts/ci/publish-image.sh DIR [TAG]
#   DIR   a directory of images/ with a Dockerfile; the image is named after it (the Dockerfile's
#         default target). DIR/TARGETS, when it exists, names more targets of the same Dockerfile,
#         one per line, each published as an image of that name (images/orca: orca-dev)
#   TAG   the tag to publish (default: the content of DIR/VERSION)
#
# Environment:
#   FORGE_URL                Forgejo's base URL in the cluster, http://<service>:<port>
#   REGISTRY_OWNER           the organization the image belongs to
#   PUBLISH_AUDIENCE         the audience of the Authorized Integration (the repository's Actions
#                            variable FORGE_PUBLISH_AUDIENCE, written by technocomplex forge-accounts)
#   ACTIONS_ID_TOKEN_REQUEST_URL, ACTIONS_ID_TOKEN_REQUEST_TOKEN
#                            set by the runner when the job has enable-openid-connect
#   OIDC_URL                 optional: where to ask for the ID token instead of FORGE_URL (tests)
#
# A tag already in the registry is never pushed again (a published version is never rebuilt): it
# is reported and left as it is. Each image passes DIR/smoke-test.sh IMAGE [TARGET] before its push.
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
forge=${FORGE_URL:-}
forge=${forge%/}
forge=${forge,,}
[[ $forge =~ ^(https?)://([a-z0-9.-]+(:[0-9]+)?)$ ]] || fail "FORGE_URL is not http(s)://<host>[:<port>]"
scheme=${BASH_REMATCH[1]}
registry=${BASH_REMATCH[2]}
# The loopback (the permission tests' throwaway Forgejo): Docker allows clear HTTP to it by default,
# but Docker 29 drops that default once any insecure registry is set, so the daemon must list it
# (charts/forgejo-runner sets it back next to Forgejo's Service).
if [ "$scheme" = http ] && [[ $registry =~ ^(127\.[0-9.]+|localhost)(:[0-9]+)?$ ]]; then
  cidrs=$(docker info --format '{{json .RegistryConfig.InsecureRegistryCIDRs}}') \
    || fail "cannot read the Docker daemon's settings"
  [[ $cidrs == *'"127.0.0.0/8"'* ]] \
    || fail "the Docker daemon does not allow clear HTTP to the loopback ($registry): its insecure CIDRs are $cidrs; add --insecure-registry=127.0.0.0/8 (charts/forgejo-runner)"
elif [ "$scheme" = http ]; then
  # The daemon must allow clear HTTP for this very host (charts/forgejo-runner: --insecure-registry
  # from forgejo.url); otherwise the push would fail after the build, or go elsewhere.
  insecure=$(docker info --format '{{range $name, $index := .RegistryConfig.IndexConfigs}}{{if not $index.Secure}}{{$name}} {{end}}{{end}}') \
    || fail "cannot read the Docker daemon's settings"
  [[ " $insecure " == *" $registry "* ]] \
    || fail "the Docker daemon does not allow clear HTTP to $registry (FORGE_URL): its --insecure-registry hosts are '${insecure% }'; the runner's forgejo.url and the job's server_url must be the same Service (charts/forgejo-runner)"
fi
owner=$(tr '[:upper:]' '[:lower:]' <<<"${REGISTRY_OWNER:-}")
[[ $owner =~ ^[a-z0-9][a-z0-9._-]*$ ]] || fail "REGISTRY_OWNER is not an organization name"
[ -n "${PUBLISH_AUDIENCE:-}" ] \
  || fail "the repository has no Actions variable FORGE_PUBLISH_AUDIENCE: run technocomplex forge-accounts (docs/forge.md#the-tools-image)"
if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
  fail "no OpenID Connect token for this job: it needs enable-openid-connect: true"
fi
# The runner's URL from its api/actions/ segment on (a ROOT_URL sub-path is the public address's),
# asked of the Service: api/actions/_apis/pipelines/workflows/<run>/idtoken?...
oidc=${OIDC_URL:-$forge}
oidc=${oidc%/}
case $ACTIONS_ID_TOKEN_REQUEST_URL in
  */api/actions/*) token_path=api/actions/${ACTIONS_ID_TOKEN_REQUEST_URL#*/api/actions/} ;;
  *) fail "ACTIONS_ID_TOKEN_REQUEST_URL has no /api/actions/ path" ;;
esac
id_token_url=$oidc/$token_path
# The images: the default target, named after DIR, then each target of DIR/TARGETS.
images=("$name:")
if [ -f "$dir/TARGETS" ]; then
  # `|| [ -n ... ]`: a last line without its newline is read too.
  while read -r target _ || [ -n "${target:-}" ]; do
    case $target in '' | '#'*) continue ;; esac
    [[ $target =~ ^[a-z0-9][a-z0-9._-]*$ ]] || fail "$dir/TARGETS: '$target' is not an image name"
    images+=("$target:$target")
  done <"$dir/TARGETS"
fi

work=$(mktemp -d)
export DOCKER_CONFIG=$work/docker
mkdir -m 700 "$DOCKER_CONFIG"
trap 'rm -rf "$work"' EXIT
# A header file (mode 600) keeps a token off every command line.
header() { # NAME VALUE -> a file with `NAME: VALUE`
  local file
  file=$(mktemp "$work/header.XXXXXX")
  printf '%s: %s\n' "$1" "$2" >"$file"
  printf '%s' "$file"
}
# Asks Forgejo for a JSON answer; prints its body, or fails with what came back instead.
get_json() { # WHAT URL CURL-ARGS...
  local what=$1 url=$2 code
  shift 2
  code=$(curl -sS --retry 3 -o "$work/answer" -w '%{http_code}' "$@" "$url") \
    || fail "$what: $url cannot be reached"
  if [ "$code" != 200 ] || ! jq -e . "$work/answer" >/dev/null 2>&1; then
    fail "$what: $url answered HTTP $code, not JSON: $(head -c 200 "$work/answer" | tr -s '[:space:]' ' ')"
  fi
  cat "$work/answer"
}

# Logs in with a new ID token, for the integration's audience: before the check, and again before
# the push, since a token lasts an hour (Forgejo's default) and a build may last longer.
registry_token=''
login() {
  local jwt request basic
  request=$(header Authorization "bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN")
  jwt=$(get_json "the job's OpenID Connect token" "$id_token_url" -G -H "@$request" \
    --data-urlencode "audience=$PUBLISH_AUDIENCE" | jq -r '.value // empty')
  [ -n "$jwt" ] || fail "Forgejo issued no OpenID Connect token"
  echo "::add-mask::$jwt"
  # The registry reads the ID token from a Basic password, and ignores the user name.
  basic=$(header Authorization "Basic $(printf 'release:%s' "$jwt" | base64 -w0)")
  registry_token=$(get_json "the registry's token (refused: are this repository, workflow and ref those of the Authorized Integration, docs/forge.md#the-tools-image?)" \
    "$forge/v2/token" -H "@$basic" | jq -r '.token // empty')
  [ -n "$registry_token" ] || fail "the forge's registry gave no token"
  echo "::add-mask::$registry_token"
  # Docker sends a `registrytoken` as is, without the challenge that names the public address.
  REGISTRY=$registry TOKEN=$registry_token jq -n '{auths: {(env.REGISTRY): {registrytoken: env.TOKEN}}}' \
    >"$DOCKER_CONFIG/config.json"
}
login

# Built only when the registry says the tag does not exist (404): any other answer (the registry
# down, a refused token) stops here, rather than push again over a version that may be published.
publish() { # NAME TARGET (empty: the Dockerfile's default)
  local name=$1 target=$2 repository image bearer code
  repository=$owner/$name
  image=$registry/$repository:$tag
  bearer=$(header Authorization "Bearer $registry_token")
  code=$(curl -sS --retry 3 -o /dev/null -w '%{http_code}' -I -H "@$bearer" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' \
    "$forge/v2/$repository/manifests/$tag") || fail "cannot reach the forge's registry at $forge"
  case $code in
    200)
      echo "$repository:$tag is already published: a published version is never rebuilt."
      return 0 ;;
    404) ;;
    *) fail "cannot tell whether $repository:$tag is published: the registry answered HTTP $code" ;;
  esac
  echo "==> Build $repository:$tag${target:+ (target $target)}"
  docker build --file "$dir/Dockerfile" ${target:+--target "$target"} --tag "$image" .
  if [ -x "$dir/smoke-test.sh" ]; then
    echo "==> Smoke test of $repository:$tag"
    "$dir/smoke-test.sh" "$image" ${target:+"$target"}
  fi
  echo "==> Push $repository:$tag (to the forge's registry, at $registry in the cluster)"
  login
  docker push "$image"
  docker rmi "$image" >/dev/null 2>&1 || true
  echo "Published $repository:$tag"
}
for entry in "${images[@]}"; do
  publish "${entry%%:*}" "${entry#*:}"
done
