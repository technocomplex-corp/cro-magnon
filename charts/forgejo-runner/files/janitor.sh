#!/bin/sh
# The janitor of a warm runner (charts/forgejo-runner, keda mode): bounds what the runner keeps
# between jobs, every INTERVAL_SECONDS.
#   - containers older than MAX_AGE_SECONDS (at least the longest job), running or not, and the
#     networks as old: no job can still use them; a job that started a container and did not
#     remove it leaves it there;
#   - the files of SCRATCH (the runner's /tmp) older than that;
#   - once the Docker daemon holds more than PRUNE_ABOVE_GB, the images, volumes and build cache
#     that no container uses, while no container runs (a job that runs none may be pulling an
#     image at that moment: it pulls it again if it is gone).
# JANITOR_ONCE=1 runs one pass (test/forge/runner-janitor.sh).
set -u

log() { echo "janitor: $*"; }

# Sum of Docker's sizes (`1.5GB`, `120.3MB`, `0B`: decimal units) in bytes, from stdin.
sum_bytes() {
  awk '{
    s = $1; n = s + 0; u = s; sub(/^[0-9.]+/, "", u)
    m = 1
    if (u == "kB" || u == "KB") m = 1e3; else if (u == "MB") m = 1e6
    else if (u == "GB") m = 1e9; else if (u == "TB") m = 1e12
    t += n * m
  } END { printf "%.0f\n", t }'
}

pass() {
  now=$(date -u +%s)
  for id in $(docker ps -aq --no-trunc); do
    created=$(docker inspect -f '{{.Created}}' "$id" 2>/dev/null) || continue
    since=$(date -u -d "$(echo "$created" | cut -c1-19 | tr T ' ')" +%s 2>/dev/null) || continue
    if [ $((now - since)) -gt "$MAX_AGE_SECONDS" ]; then
      docker rm -f "$id" > /dev/null && log "removed the container $id, left by a job"
    fi
  done
  docker network prune -f --filter "until=${MAX_AGE_SECONDS}s" > /dev/null
  find "$SCRATCH" -mindepth 1 -maxdepth 1 -mmin +$((MAX_AGE_SECONDS / 60)) -exec rm -rf {} + 2> /dev/null

  used=$(docker system df --format '{{.Size}}' | sum_bytes)
  limit=$((PRUNE_ABOVE_GB * 1000000000))
  if [ "$used" -gt "$limit" ]; then
    if [ -n "$(docker ps -q)" ]; then
      log "the daemon holds $used bytes, above $limit, but containers run: next pass"
    else
      docker image prune -af > /dev/null
      docker builder prune -af > /dev/null
      docker volume prune -af > /dev/null
      log "the daemon held $used bytes, above $limit: pruned what no container uses"
    fi
  fi
}

if [ "${JANITOR_ONCE:-}" = 1 ]; then
  pass
  exit 0
fi
# PID 1 of its container: without a trap, the shell ignores SIGTERM, and the pod would wait its
# whole grace period (the Docker daemon, a native sidecar, stops only after the janitor).
trap 'exit 0' TERM INT
while true; do
  pass
  sleep "$INTERVAL_SECONDS" &
  wait $!
done
