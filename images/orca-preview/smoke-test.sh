#!/usr/bin/env bash
# Smoke test of Dev's preview image (images/orca-preview), with Docker: Caddy starts as charts/dev
# runs it (UID 1000, a read-only root filesystem, only NET_BIND_SERVICE) and answers its own health
# request, and proxies to port 8080 (a bad gateway while nothing listens there). Run by the
# dev-images workflow on pull requests, and by scripts/ci/publish-image.sh before it pushes.
#
# Usage: images/orca-preview/smoke-test.sh IMAGE
set -euo pipefail

[ "$#" -eq 1 ] || { echo "usage: $0 IMAGE" >&2; exit 2; }
image=$1
name="orca-preview-smoke-$$"
fail() {
  echo "FAIL: $*" >&2
  docker logs "$name" 2>&1 | tail -20 >&2 || true
  exit 1
}
trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT

docker run --detach --name "$name" --user 1000:1000 --read-only --tmpfs /tmp \
  --cap-drop ALL --cap-add NET_BIND_SERVICE --security-opt no-new-privileges \
  --env ORCA_PREVIEW_PORT=8094 --env ORCA_PREVIEW_TARGET_PORT=8080 \
  --env XDG_DATA_HOME=/tmp/caddy/data --env XDG_CONFIG_HOME=/tmp/caddy/config \
  "$image" >/dev/null
healthy=''
for _ in $(seq 30); do
  [ "$(docker inspect -f '{{.State.Running}}' "$name")" = true ] || fail "Caddy exited"
  if docker exec "$name" wget -q -O /dev/null --header 'X-Orca-Preview-Health: 1' http://127.0.0.1:8094/ 2>/dev/null; then
    healthy=1
    break
  fi
  sleep 1
done
[ -n "$healthy" ] || fail "Caddy does not answer its health request"
# Nothing listens on 8080: the proxy answers 502, which wget reports as a server error.
if docker exec "$name" wget -q -O /dev/null http://127.0.0.1:8094/ 2>"/tmp/$name.err"; then
  fail "a request reached something on port 8080"
fi
grep -q '502' "/tmp/$name.err" || fail "the proxy did not answer 502 without a dev server: $(cat "/tmp/$name.err")"
rm -f "/tmp/$name.err"
echo "OK: $image"
