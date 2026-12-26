#!/usr/bin/env bash
# Test build through rootless BuildKit, as the forge runs it (docs/forge.md#tests), on a machine
# with Docker (the CI runner), never on the cluster:
#   - BuildKit's rootless image, as UID 1000, with the seccomp profile the nodes must provide
#     (charts/buildkit/seccomp/buildkit-rootless.json) and the flags of charts/buildkit;
#   - mutual TLS with certificates from scripts/forge/buildkit-certs.sh: a client without a
#     certificate is refused;
#   - the runner's tools image, without any Docker daemon, creates the buildx remote builder
#     (forge-buildx), logs in to a registry (forge-registry-login) and builds an image, pushed
#     with a per-repository registry cache.
#
# Usage: buildkit-build.sh <tools-image>
# AppArmor: on Ubuntu 24.04, Docker's default profile forbids the user namespaces rootlesskit
# creates, so BuildKit runs here with AppArmor unconfined, and the host needs
# `sysctl kernel.apparmor_restrict_unprivileged_userns=0` (the workflow sets it); see
# docs/forge.md#buildkit-on-talos for the nodes.
set -euo pipefail

tools_image="${1:?usage: buildkit-build.sh <tools-image>}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
network="forge-buildkit-test-$$"
buildkit_image="$(yq '.image.repository + ":" + .image.tag' "$root/charts/buildkit/values.yaml")"
registry_image=docker.io/library/registry:3.1.5

cleanup() {
  docker logs buildkit-$$ > "$work/buildkit.log" 2>&1 || true
  docker rm -f "buildkit-$$" "registry-$$" > /dev/null 2>&1 || true
  docker network rm "$network" > /dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
fail() {
  echo "FAIL: $*" >&2
  echo "--- BuildKit logs" >&2
  docker logs "buildkit-$$" >&2 || true
  exit 1
}

"$root/scripts/forge/buildkit-certs.sh" "$work/certs" buildkit > /dev/null
# Test only: the containers run as UID 1000, not as the user who generated the files.
chmod 755 "$work/certs"
chmod 644 "$work/certs"/*
mkdir "$work/server" "$work/client"
cp "$work/certs/ca.pem" "$work/server/ca.pem"
cp "$work/certs/server.pem" "$work/server/cert.pem"
cp "$work/certs/server-key.pem" "$work/server/key.pem"
cp "$work/certs/ca.pem" "$work/client/ca.pem"
cp "$work/certs/client.pem" "$work/client/cert.pem"
cp "$work/certs/client-key.pem" "$work/client/key.pem"

mapfile -t extra_args < <(yq '.extraArgs[]' "$root/charts/buildkit/values.yaml")
docker network create "$network" > /dev/null
docker run -d --name "registry-$$" --network "$network" --network-alias registry "$registry_image" > /dev/null
echo "==> Rootless BuildKit ($buildkit_image)"
docker run -d --name "buildkit-$$" --network "$network" --network-alias buildkit \
  --user 1000:1000 \
  --security-opt "seccomp=$root/charts/buildkit/seccomp/buildkit-rootless.json" \
  --security-opt apparmor=unconfined \
  --tmpfs /home/user/.local/share/buildkit:uid=1000,gid=1000,exec \
  -v "$work/server:/certs:ro" \
  "$buildkit_image" \
  --addr unix:///run/user/1000/buildkit/buildkitd.sock --addr tcp://0.0.0.0:1234 \
  --tlscacert /certs/ca.pem --tlscert /certs/cert.pem --tlskey /certs/key.pem \
  "${extra_args[@]}" > /dev/null
for _ in $(seq 30); do
  docker exec "buildkit-$$" buildctl --addr unix:///run/user/1000/buildkit/buildkitd.sock debug workers \
    > /dev/null 2>&1 && break
  sleep 2
done
docker exec "buildkit-$$" buildctl --addr unix:///run/user/1000/buildkit/buildkitd.sock debug workers \
  || fail "BuildKit did not start"

run_tools() {
  docker run --rm --network "$network" --user 1000:1000 --read-only \
    --tmpfs /home/runner:uid=1000,gid=1000 --tmpfs /tmp \
    -e BUILDKIT_HOST=tcp://buildkit:1234 -e BUILDKIT_TLS_DIR=/etc/buildkit-client \
    -e DOCKER_HOST=unix:///nonexistent/docker.sock \
    -v "$work/client:/etc/buildkit-client:ro" -v "$root/test/forge/build:/src:ro" \
    "$tools_image" bash -ec "$1"
}

echo "==> A client without a certificate is refused"
if run_tools 'curl -sS --max-time 10 --cacert /etc/buildkit-client/ca.pem https://buildkit:1234/ -o /dev/null'; then
  fail "BuildKit accepted a TLS client without a certificate"
fi

echo "==> Build and push from the tools image, without a Docker daemon"
run_tools '
  forge-buildx
  printf "%s" unused | forge-registry-login registry:5000 ci
  docker buildx build --builder forge --progress plain \
    --output type=image,name=registry:5000/example/app:ci,push=true,registry.insecure=true \
    --cache-to type=registry,ref=registry:5000/example/app:buildcache,mode=max,registry.insecure=true \
    /src
  crane --insecure manifest registry:5000/example/app:ci > /dev/null
  crane --insecure manifest registry:5000/example/app:buildcache > /dev/null
  echo "image and per-repository cache pushed"
' || fail "the build through BuildKit failed"

echo "OK: rootless BuildKit builds through mutual TLS, with the nodes' seccomp profile"
