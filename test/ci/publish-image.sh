#!/usr/bin/env bash
# Test of scripts/ci/publish-image.sh against stubs of curl (Forgejo's OpenID Connect token) and
# docker (the registry): the job's token, asked for the integration's audience, is the registry
# login; a tag already published is never built again; a new one is built, logged in again, pushed;
# the token is never printed unmasked; a missing audience or token stops it before any login.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/repo/images/tool"
echo 'FROM scratch' >"$work/repo/images/tool/Dockerfile"
echo 1.2.3 >"$work/repo/images/tool/VERSION"
# Not a real token: a placeholder the stubs pass around.
jwt=test-job-oidc-token
cat >"$work/bin/curl" <<EOF
#!/usr/bin/env bash
echo "curl \$*" >>"$work/log"
[[ " \$* " == *' -H Authorization: bearer request-token '* ]] || exit 22
[[ " \$* " == *' --data-urlencode audience=u:5:abc '* ]] || exit 22
printf '{"value": "%s"}\n' "$jwt"
EOF
cat >"$work/bin/docker" <<EOF
#!/usr/bin/env bash
case \$1 in
  login)
    echo "docker login \$2 \$3 \$4 \$5 \$(cat)" >>"$work/log" ;;
  manifest)
    echo "docker manifest \$*" >>"$work/log"
    [ ! -e "$work/registry-down" ] || { echo 'received unexpected HTTP status: 502 Bad Gateway' >&2; exit 1; }
    [ -e "$work/published" ] || { echo "no such manifest: \$3" >&2; exit 1; } ;;
  *) echo "docker \$*" >>"$work/log" ;;
esac
EOF
chmod +x "$work/bin/curl" "$work/bin/docker"
publish() {
  (cd "$work/repo" && PATH="$work/bin:$PATH" REGISTRY=forge.example.com REGISTRY_OWNER=Example \
    PUBLISH_AUDIENCE=u:5:abc ACTIONS_ID_TOKEN_REQUEST_URL='https://forge.example.com/api/actions/_apis/pipelines/workflows/1/idtoken?api-version=2.0' \
    ACTIONS_ID_TOKEN_REQUEST_TOKEN=request-token "$@" bash "$root/scripts/ci/publish-image.sh" images/tool)
}

# A new version: logged in, checked, built, logged in again, pushed.
publish >"$work/out" 2>&1 || { cat "$work/out"; fail "the publication failed"; }
grep -qx "docker login forge.example.com --username release --password-stdin $jwt" "$work/log" \
  || fail "the job's token is not the registry login: $(cat "$work/log")"
[ "$(grep -c '^docker login' "$work/log")" = 2 ] || fail "not logged in again before the push"
grep -qx 'docker build --file images/tool/Dockerfile --tag forge.example.com/example/tool:1.2.3 .' "$work/log" \
  || fail "not built as forge.example.com/example/tool:1.2.3: $(cat "$work/log")"
grep -qx 'docker push forge.example.com/example/tool:1.2.3' "$work/log" || fail "not pushed"
grep -q "::add-mask::$jwt" "$work/out" || fail "the token is not masked"
[ "$(grep -c -F "$jwt" "$work/out")" = "$(grep -c "::add-mask::" "$work/out")" ] || fail "the token was printed"

# Already published: nothing built nor pushed.
touch "$work/published"
: >"$work/log"
publish >"$work/out" 2>&1 || { cat "$work/out"; fail "the run on a published version failed"; }
grep -q 'already published' "$work/out" || fail "a published version is not reported"
! grep -qE '^docker (build|push)' "$work/log" || fail "a published version was built or pushed again"

# The registry failing the check: stops, nothing built nor pushed.
rm "$work/published"
touch "$work/registry-down"
: >"$work/log"
if publish >"$work/out" 2>&1; then fail "published although the registry could not say whether the tag exists"; fi
grep -q 'cannot tell whether' "$work/out" || fail "registry down: $(cat "$work/out")"
! grep -qE '^docker (build|push)' "$work/log" || fail "built or pushed although the registry could not say"
rm "$work/registry-down"

# No audience, no token: stops before any login.
: >"$work/log"
if publish env PUBLISH_AUDIENCE= >"$work/out" 2>&1; then fail "ran without the audience"; fi
grep -q 'FORGE_PUBLISH_AUDIENCE' "$work/out" || fail "no audience: $(cat "$work/out")"
if publish env ACTIONS_ID_TOKEN_REQUEST_TOKEN= >"$work/out" 2>&1; then fail "ran without the job's token"; fi
grep -q 'enable-openid-connect' "$work/out" || fail "no token: $(cat "$work/out")"
[ ! -s "$work/log" ] || fail "logged in without an audience or a token"
echo "OK: scripts/ci/publish-image.sh"
