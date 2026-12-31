#!/usr/bin/env bash
# Smoke test of Dev's runtime image (images/orca), with Docker: the runtime starts as charts/dev
# runs it (UID 1000, every capability dropped, no privilege escalation, a fresh home volume) and
# its health check passes, Orca and Claude Code are the pinned versions with their updates
# blocked, and the console, the same image with its own command, answers its health endpoint and
# refuses a request without Cloudflare Access. Run by the dev-images workflow on pull requests,
# and by scripts/ci/publish-image.sh before it pushes a release.
#
# Usage: images/orca/smoke-test.sh IMAGE
set -euo pipefail

[ "$#" -eq 1 ] || { echo "usage: $0 IMAGE" >&2; exit 2; }
image=$1
dockerfile="$(cd "$(dirname "$0")" && pwd)/Dockerfile"
name="orca-smoke-$$"
fail() {
  echo "FAIL: $*" >&2
  docker logs "$name" 2>&1 | tail -40 >&2 || true
  exit 1
}
cleanup() {
  docker rm -f "$name" "$name-console" >/dev/null 2>&1 || true
  docker volume rm "$name-home" >/dev/null 2>&1 || true
}
trap cleanup EXIT

as_chart=(--user 1000:1000 --cap-drop ALL --security-opt no-new-privileges --shm-size 1g)
docker volume create "$name-home" >/dev/null
# The volume's root to the pod's user, as the pod's fsGroup does (docs/dev.md#the-home).
docker run --rm --user 0 --mount "type=volume,source=$name-home,target=/srv/orca" \
  --entrypoint chown "$image" 1000:1000 /srv/orca
echo "==> The runtime starts and its health check passes"
docker run --detach --name "$name" "${as_chart[@]}" \
  --mount "type=volume,source=$name-home,target=/srv/orca" \
  --env ORCA_PAIRING_ADDRESS=192.0.2.10 \
  "$image" >/dev/null
healthy=''
for _ in $(seq 90); do
  [ "$(docker inspect -f '{{.State.Running}}' "$name")" = true ] || fail "the runtime exited"
  if docker exec "$name" /usr/local/bin/orca-healthcheck >/dev/null 2>&1; then healthy=1; break; fi
  sleep 2
done
[ -n "$healthy" ] || fail "the runtime's health check did not pass within 180 seconds"
docker exec "$name" /usr/local/bin/orca-healthcheck

echo "==> The pinned versions, updates blocked"
pinned() { sed -n "s/^ARG $1=\"\{0,1\}\([^\"]*\)\"\{0,1\}$/\1/p" "$dockerfile"; }
orca_version=$(docker exec "$name" cat /opt/orca/VERSION)
[ "$orca_version" = "$(pinned ORCA_VERSION)" ] || fail "Orca $orca_version, not the pinned $(pinned ORCA_VERSION)"
claude_version=$(docker exec "$name" claude --version)
[[ $claude_version == "$(pinned CLAUDE_CODE_VERSION)"* ]] || fail "Claude Code $claude_version, not the pinned $(pinned CLAUDE_CODE_VERSION)"
[ "$(docker exec "$name" printenv DISABLE_UPDATES)" = 1 ] || fail "DISABLE_UPDATES is not 1"
[ "$(docker exec "$name" printenv DISABLE_AUTOUPDATER)" = 1 ] || fail "DISABLE_AUTOUPDATER is not 1"
[ "$(docker exec "$name" id -u)" = 1000 ] || fail "the runtime does not run as UID 1000"
echo "    Orca $orca_version, Claude Code $claude_version"

echo "==> The console: its health endpoint, and no access without Cloudflare Access"
docker run --detach --name "$name-console" "${as_chart[@]}" --network "container:$name" \
  --mount "type=volume,source=$name-home,target=/srv/orca" \
  --env ORCA_PAIRING_ADDRESS=192.0.2.10 --env ORCA_CONSOLE_PORT=8093 \
  --env CF_ACCESS_TEAM_DOMAIN=https://example-team.cloudflareaccess.com \
  --env CF_ACCESS_AUD=smoke-test-placeholder \
  --entrypoint python3 "$image" /opt/orca-console/app.py >/dev/null
answered=''
for _ in $(seq 30); do
  if docker exec "$name" curl -fsS -o /dev/null http://127.0.0.1:8093/healthz 2>/dev/null; then answered=1; break; fi
  sleep 1
done
[ -n "$answered" ] || { docker logs "$name-console" 2>&1 | tail -20 >&2; fail "the console's /healthz does not answer"; }
# Configured with a placeholder Access application: a request without a token is refused before
# any key is fetched.
status=$(docker exec "$name" curl -sS -o /dev/null -w '%{http_code}' http://127.0.0.1:8093/)
[ "$status" = 401 ] || fail "the console answers $status without a Cloudflare Access token, expected 401"
echo "OK: $image"
