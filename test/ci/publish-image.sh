#!/usr/bin/env bash
# Test of scripts/ci/publish-image.sh against stubs of curl (Forgejo: the ID token, the registry's
# token and manifests) and docker: every request goes to FORGE_URL, never to the public address the
# runner names the ID token with (#141); the registry's token reaches Docker as a ready token; a
# tag already published is never built again; a new one is built, logged in again, pushed; a
# registry error or a login page instead of JSON stops it with what came back; no token is printed
# unmasked; a missing audience or ID token stops it before any request; the targets of a TARGETS
# file are published too, each under its own name, and each checked on its own.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/repo/images/tool"
echo 'FROM scratch' >"$work/repo/images/tool/Dockerfile"
echo 1.2.3 >"$work/repo/images/tool/VERSION"
# Placeholders the stubs pass around, not real tokens.
jwt=test-job-oidc-token
registry_token=test-registry-token
forge=http://forgejo-http.forgejo.svc:3000
# curl: the arguments (headers read from their @files) logged; the answer chosen by the URL.
cat >"$work/bin/curl" <<EOF
#!/usr/bin/env bash
args=()
out=/dev/stdout write=''
while [ "\$#" -gt 0 ]; do
  case \$1 in
    -o) out=\$2; shift 2 ;;
    -w) write=\$2; shift 2 ;;
    -H) if [ "\${2#@}" != "\$2" ]; then args+=("-H \$(cat "\${2#@}")"); else args+=("-H \$2"); fi; shift 2 ;;
    *) args+=("\$1"); shift ;;
  esac
done
url=\${args[-1]}
echo "curl \${args[*]}" >>"$work/log"
answer() { printf '%s' "\$2" >"\$out"; [ -z "\$write" ] || printf '%s' "\$1"; }
case \$url in
  https://forge.example.com/*) answer 302 '<html><head><title>302 Found</title></head></html>' ;;
  $forge/api/actions/_apis/pipelines/workflows/1/idtoken*)
    if [ -e "$work/login-page" ]; then answer 302 '<html><head><title>302 Found</title></head></html>'
    else answer 200 '{"value": "$jwt"}'; fi ;;
  $forge/v2/token) answer 200 '{"token": "$registry_token"}' ;;
  $forge/v2/example/tool/manifests/*)
    if [ -e "$work/registry-down" ]; then answer 502 ''
    elif [ -e "$work/published" ]; then answer 200 ''
    else answer 404 ''; fi ;;
  $forge/v2/example/tool-extra/manifests/*)
    if [ -e "$work/extra-published" ]; then answer 200 ''; else answer 404 ''; fi ;;
  *) echo "unexpected URL: \$url" >&2; exit 7 ;;
esac
EOF
cat >"$work/bin/docker" <<EOF
#!/usr/bin/env bash
# The daemon's hosts allowed in clear HTTP: Forgejo's Service, unless the test says otherwise;
# its insecure CIDRs: the loopback, unless the test says otherwise.
if [ "\$1" = info ] && [[ "\$*" == *InsecureRegistryCIDRs* ]]; then cat "$work/cidrs" 2>/dev/null || echo '["::1/128","127.0.0.0/8"]'; exit 0; fi
if [ "\$1" = info ]; then cat "$work/insecure" 2>/dev/null || echo "forgejo-http.forgejo.svc:3000 "; exit 0; fi
echo "docker \$*" >>"$work/log"
[ "\$1" != push ] || cp "\$DOCKER_CONFIG/config.json" "$work/pushed-config.json"
EOF
chmod +x "$work/bin/curl" "$work/bin/docker"
publish() {
  (cd "$work/repo" && PATH="$work/bin:$PATH" FORGE_URL="$forge" REGISTRY_OWNER=Example \
    PUBLISH_AUDIENCE=u:5:abc ACTIONS_ID_TOKEN_REQUEST_TOKEN=request-token \
    ACTIONS_ID_TOKEN_REQUEST_URL='https://forge.example.com/api/actions/_apis/pipelines/workflows/1/idtoken?api-version=2.0' \
    "$@" bash "$root/scripts/ci/publish-image.sh" images/tool)
}

# A new version: the ID token from Forgejo's Service, the registry's token, the check, the build,
# a new login, the push with the token as a ready token.
publish >"$work/out" 2>&1 || { cat "$work/out"; fail "the publication failed"; }
! grep -q 'forge.example.com' "$work/log" || fail "a request went to the public address: $(cat "$work/log")"
grep -qF "curl -sS --retry 3 -G -H Authorization: bearer request-token --data-urlencode audience=u:5:abc $forge/api/actions/_apis/pipelines/workflows/1/idtoken?api-version=2.0" "$work/log" \
  || fail "the ID token was not asked of Forgejo's Service for the audience: $(cat "$work/log")"
basic=$(printf 'release:%s' "$jwt" | base64 -w0)
grep -qF -- "-H Authorization: Basic $basic $forge/v2/token" "$work/log" || fail "the registry's token was not asked with the ID token"
grep -qF -- "-H Authorization: Bearer $registry_token" "$work/log" || fail "the manifest check did not use the registry's token"
[ "$(grep -c "$forge/v2/token" "$work/log")" = 2 ] || fail "not logged in again before the push"
grep -qx 'docker build --file images/tool/Dockerfile --tag forgejo-http.forgejo.svc:3000/example/tool:1.2.3 .' "$work/log" \
  || fail "not built for the registry at Forgejo's Service: $(cat "$work/log")"
grep -qx 'docker push forgejo-http.forgejo.svc:3000/example/tool:1.2.3' "$work/log" || fail "not pushed"
[ "$(jq -r '.auths["forgejo-http.forgejo.svc:3000"].registrytoken' "$work/pushed-config.json")" = "$registry_token" ] \
  || fail "Docker was not given the registry's token as a ready token: $(cat "$work/pushed-config.json")"
for secret in "$jwt" "$registry_token"; do
  grep -q "::add-mask::$secret" "$work/out" || fail "a token is not masked"
done
for secret in "$jwt" "$registry_token"; do
  [ "$(grep -c -F "$secret" "$work/out")" = "$(grep -c -F "::add-mask::$secret" "$work/out")" ] \
    || fail "a token was printed: $(cat "$work/out")"
done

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
grep -q 'cannot tell whether example/tool:1.2.3 is published: the registry answered HTTP 502' "$work/out" || fail "registry down: $(cat "$work/out")"
! grep -qE '^docker (build|push)' "$work/log" || fail "built or pushed although the registry could not say"
rm "$work/registry-down"

# A login page instead of the ID token (#141): stops with what came back, not a jq error.
touch "$work/login-page"
if publish >"$work/out" 2>&1; then fail "published without an ID token"; fi
grep -q "answered HTTP 302, not JSON: <html>" "$work/out" || fail "a login page is not reported: $(cat "$work/out")"
! grep -q 'parse error' "$work/out" || fail "jq parsed a login page: $(cat "$work/out")"
rm "$work/login-page"

# A daemon that does not allow clear HTTP to the job's Forgejo: stops before any request.
echo "other.example.com:3000 " >"$work/insecure"
: >"$work/log"
if publish >"$work/out" 2>&1; then fail "published with a daemon that does not allow clear HTTP to Forgejo's Service"; fi
grep -q "does not allow clear HTTP to forgejo-http.forgejo.svc:3000" "$work/out" || fail "the daemon's mismatch is not reported: $(cat "$work/out")"
[ ! -s "$work/log" ] || fail "a request was made with the daemon's mismatch"
rm "$work/insecure"

# A Forgejo on the loopback with a daemon that dropped Docker's default insecure loopback (Docker
# 29 with another insecure registry, #156): stops before any request.
echo '["10.0.0.0/8"]' >"$work/cidrs"
: >"$work/log"
if publish env FORGE_URL=http://127.0.0.1:3000 >"$work/out" 2>&1; then fail "published with a daemon that does not allow clear HTTP to the loopback"; fi
grep -q "does not allow clear HTTP to the loopback (127.0.0.1:3000)" "$work/out" || fail "the loopback's mismatch is not reported: $(cat "$work/out")"
[ ! -s "$work/log" ] || fail "a request was made with the loopback's mismatch"
rm "$work/cidrs"

# A public address with a sub-path: the ID token is still asked of the Service, at api/actions/.
: >"$work/log"
publish env ACTIONS_ID_TOKEN_REQUEST_URL='https://forge.example.com/forgejo/api/actions/_apis/pipelines/workflows/1/idtoken?api-version=2.0' \
  >"$work/out" 2>&1 || { cat "$work/out"; fail "the publication with a sub-path failed"; }
grep -qF "$forge/api/actions/_apis/pipelines/workflows/1/idtoken?api-version=2.0" "$work/log" || fail "the sub-path reached the Service: $(cat "$work/log")"

# No audience, no ID token: stops before any request.
: >"$work/log"
if publish env PUBLISH_AUDIENCE= >"$work/out" 2>&1; then fail "ran without the audience"; fi
grep -q 'FORGE_PUBLISH_AUDIENCE' "$work/out" || fail "no audience: $(cat "$work/out")"
if publish env ACTIONS_ID_TOKEN_REQUEST_TOKEN= >"$work/out" 2>&1; then fail "ran without the job's token"; fi
grep -q 'enable-openid-connect' "$work/out" || fail "no token: $(cat "$work/out")"
if publish env FORGE_URL=https://forge.example.com/sub >"$work/out" 2>&1; then fail "ran with a FORGE_URL with a path"; fi
[ ! -s "$work/log" ] || fail "a request was made without an audience, a token or a valid FORGE_URL"
# A TARGETS file: the default target as images/tool, then each target under its own name, smoke
# tested with its target; one already published is left as it is, the others still published.
# Its last line without a newline: read too.
printf '# more targets\ntool-extra' >"$work/repo/images/tool/TARGETS"
printf '#!/bin/sh\necho "smoke $*" >>"%s/log"\n' "$work" >"$work/repo/images/tool/smoke-test.sh"
chmod +x "$work/repo/images/tool/smoke-test.sh"
: >"$work/log"
publish >"$work/out" 2>&1 || { cat "$work/out"; fail "the publication with TARGETS failed"; }
{ grep -qx 'docker build --file images/tool/Dockerfile --tag forgejo-http.forgejo.svc:3000/example/tool:1.2.3 .' "$work/log" \
  && grep -qx 'docker build --file images/tool/Dockerfile --target tool-extra --tag forgejo-http.forgejo.svc:3000/example/tool-extra:1.2.3 .' "$work/log" \
  && grep -qx 'smoke forgejo-http.forgejo.svc:3000/example/tool-extra:1.2.3 tool-extra' "$work/log" \
  && grep -qx 'smoke forgejo-http.forgejo.svc:3000/example/tool:1.2.3' "$work/log" \
  && grep -qx 'docker push forgejo-http.forgejo.svc:3000/example/tool-extra:1.2.3' "$work/log"; } \
  || fail "the TARGETS file's image is not built, smoke tested and pushed: $(cat "$work/log")"
touch "$work/published"
: >"$work/log"
publish >"$work/out" 2>&1 || { cat "$work/out"; fail "the publication with TARGETS, one published, failed"; }
{ grep -q 'example/tool:1.2.3 is already published' "$work/out" \
  && grep -qx 'docker push forgejo-http.forgejo.svc:3000/example/tool-extra:1.2.3' "$work/log" \
  && ! grep -q 'example/tool:1.2.3$' <(grep '^docker' "$work/log"); } \
  || fail "one image already published stops the others, or is pushed again: $(cat "$work/log")"
rm "$work/published"
echo 'Not_A_Name' >"$work/repo/images/tool/TARGETS"
: >"$work/log"
if publish >"$work/out" 2>&1; then fail "published with an invalid TARGETS line"; fi
grep -q "is not an image name" "$work/out" || fail "an invalid TARGETS line: $(cat "$work/out")"
rm "$work/repo/images/tool/TARGETS" "$work/repo/images/tool/smoke-test.sh"
echo "OK: scripts/ci/publish-image.sh"
