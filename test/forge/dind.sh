#!/usr/bin/env bash
# Test of the runner's Docker-in-Docker sidecar, as charts/forgejo-runner renders it
# (docs/forge.md#tests), on a machine with Docker (the CI runner), never on the cluster. Two
# containers stand for the runner's pod: the sidecar `dind` with its rendered command, privileged,
# and the runner's container from the tools image as UID 1000, sharing the socket, HOME and /tmp
# volumes, on a network whose MTU is below 1500 like a cluster overlay. Checks that:
#   - the daemon answers the runner (UID 1000) on its Unix socket, and has no TCP listener;
#   - a `host` job's `docker run -v "$PWD:/w"` sees the files of its work directory;
#   - a `docker` job's container (the socket mounted at /var/run/docker.sock, its workspace in a
#     volume, as the runner does) reaches the daemon and shares its workspace with a nested
#     container through `--volumes-from "$HOSTNAME"`;
#   - a job's `services:` container is reachable by name on the job's network;
#   - the daemon's networks take the pod's MTU.
#
# Usage: dind.sh <tools-image>
set -euo pipefail

tools_image="${1:?usage: dind.sh <tools-image>}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
id="forge-dind-test-$$"
mtu=1400
alpine=docker.io/library/alpine:3.23

cleanup() {
  docker rm -f "$id-dind" > /dev/null 2>&1 || true
  docker volume rm "$id-socket" "$id-home" "$id-tmp" > /dev/null 2>&1 || true
  docker network rm "$id" > /dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
fail() {
  echo "FAIL: $*" >&2
  echo "--- daemon logs" >&2
  docker logs "$id-dind" 2>&1 | tail -40 >&2 || true
  exit 1
}

echo "==> The sidecar, as rendered"
helm template forgejo-runner "$root/charts/forgejo-runner" --set registry.host=forge.example.com --namespace forgejo-runner \
  | yq 'select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.initContainers[] | select(.name == "dind")' \
  > "$work/dind.yaml"
dind_image="$(yq '.image' "$work/dind.yaml")"
# command: /bin/sh -ec <script> dind <extra arguments, one line each>
[[ "$(yq '.command[0] + " " + .command[1]' "$work/dind.yaml")" == "/bin/sh -ec" && "$(yq '.args' "$work/dind.yaml")" == null ]] \
  || fail "the sidecar's command is no longer /bin/sh -ec <script>: update this test"
dind_script="$(yq '.command[2]' "$work/dind.yaml")"
mapfile -t dind_args < <(yq '.command[3:][]' "$work/dind.yaml")
mapfile -t dind_env < <(yq '.env[] | "--env=" + .name + "=" + .value' "$work/dind.yaml")
echo "    $dind_image"

docker network create --opt "com.docker.network.driver.mtu=$mtu" "$id" > /dev/null
for volume in socket home tmp; do docker volume create "$id-$volume" > /dev/null; done
# The pod's emptyDirs belong to the group 1000 (fsGroup).
docker run --rm -v "$id-home:/home/runner" -v "$id-tmp:/tmp" "$alpine" chown 1000:1000 /home/runner /tmp
docker run -d --name "$id-dind" --privileged --network "$id" "${dind_env[@]}" \
  -v "$id-socket:/run/dind" -v "$id-home:/home/runner" -v "$id-tmp:/tmp" \
  --entrypoint /bin/sh "$dind_image" -ec "$dind_script" "${dind_args[@]}" > /dev/null

echo "==> The runner's container and its jobs"
docker run --rm --user 1000:1000 --network "$id" --read-only \
  -v "$id-socket:/run/dind" -v "$id-home:/home/runner" -v "$id-tmp:/tmp" \
  -e HOME=/home/runner -e DOCKER_HOST=unix:///run/dind/docker.sock \
  -e ALPINE="$alpine" -e MTU="$mtu" -e ID="$id" \
  "$tools_image" bash -ec '
    fail() { echo "FAIL: $*" >&2; exit 1; }
    for _ in $(seq 120); do docker version > /dev/null 2>&1 && break; sleep 1; done
    docker version --format "    daemon {{.Server.Version}}, as UID $(id -u)" || fail "the runner cannot reach the daemon"
    docker pull -q "$ALPINE" > /dev/null

    echo "--> host job: docker run -v \$PWD:/w sees the work directory"
    mkdir -p "$HOME/work/org/repo" && cd "$HOME/work/org/repo"
    echo checked-out > file
    [[ "$(docker run --rm -v "$PWD:/w" "$ALPINE" cat /w/file)" == checked-out ]] \
      || fail "a nested container does not see the host job work directory"

    echo "--> docker job: socket mounted, nested --volumes-from \$HOSTNAME"
    docker volume create "$ID-workspace" > /dev/null
    docker network create "$ID-job" > /dev/null
    docker run -d --name "$ID-db" --network "$ID-job" --network-alias db "$ALPINE" \
      nc -l -p 5432 -e cat > /dev/null
    out="$(docker run --rm --network "$ID-job" -v "$ID-workspace:/workspace/org/repo" \
      -v /run/dind/docker.sock:/var/run/docker.sock -w /workspace/org/repo \
      docker.io/library/docker:cli sh -ec "
        echo checked-out > file
        docker run --rm --volumes-from \"\$HOSTNAME\" -w \"\$PWD\" $ALPINE cat file
        echo ping | nc -w 5 db 5432
        cat /sys/class/net/eth0/mtu")"
    echo "$out" | sed "s/^/    /"
    [[ "$(sed -n 1p <<<"$out")" == checked-out ]] || fail "a nested container does not see the docker job workspace"
    [[ "$(sed -n 2p <<<"$out")" == ping ]] || fail "the job service is not reachable by name"
    [[ "$(sed -n 3p <<<"$out")" == "$MTU" ]] || fail "the job network MTU is not the pod MTU ($MTU)"
  ' || fail "the runner's jobs"

echo "==> No TCP listener"
if docker exec "$id-dind" sh -c 'netstat -ltn 2>/dev/null | grep -E ":(2375|2376) "'; then
  fail "the daemon listens on TCP"
fi

echo "OK: the runner's Docker daemon serves its jobs"
