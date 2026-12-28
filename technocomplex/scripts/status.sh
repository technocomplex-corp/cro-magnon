#!/usr/bin/env bash
# technocomplex status: the state of the factory and of its forge, in a few lines. Reads only.
# Runs in the toolbox image through toolbox-env.sh (the kubeconfig), with /tmp on a tmpfs.
#
# Usage: status.sh
#
# Prints: whether the Kubernetes API answers; the Argo CD Applications (how many, and those not
# Synced and Healthy); and, when the forge is installed, its Applications, the runner (its pods, or
# the age of the last job of a fresh pod) and the age of the last successful run of the
# accounts (forge-config). The forge's backup is not set up for now (owner, 2026-12-28: K8up comes
# later), which it says in one line. Exits non-zero when an Application is not Synced and Healthy.
set -euo pipefail
shopt -s inherit_errexit

context=${TECHNOCOMPLEX_CONTEXT:-}
k() { kubectl ${context:+--context "$context"} "$@"; }
attention=0

# "3h ago" from an RFC 3339 time; NOW (seconds) can be set by the tests.
now=${TECHNOCOMPLEX_NOW:-$(date +%s)}
age() { # TIME -> "3h ago"
  local s since
  since=$(date -d "$1" +%s 2>/dev/null) || since=''
  s=${since:+$((now - since))}
  if [ -z "$s" ]; then echo "at $1"
  elif [ "$s" -lt 3600 ]; then echo "$((s / 60))m ago"
  elif [ "$s" -lt 172800 ]; then echo "$((s / 3600))h ago"
  else echo "$((s / 86400))d ago"; fi
}

if ! k --request-timeout 15s get --raw /readyz >/dev/null 2>&1; then
  echo "Cluster:      the Kubernetes API does not answer (context ${context:-current}): see technocomplex doctor"
  exit 1
fi
echo "Cluster:      the Kubernetes API answers (context ${context:-$(k config current-context 2>/dev/null || echo '?')})"

apps=$(k --namespace argocd get applications.argoproj.io -o json 2>/dev/null) || {
  echo "Applications: none (Argo CD is not installed: technocomplex install)"
  exit 1
}
total=$(yq -p json -oy '.items | length' <<<"$apps")
mapfile -t pending < <(yq -p json -oy '.items[]
  | select(.status.sync.status != "Synced" or .status.health.status != "Healthy")
  | .metadata.name + " (" + (.status.sync.status // "?") + ", " + (.status.health.status // "?") + ")"' <<<"$apps")
if [ "${#pending[@]}" -eq 0 ]; then
  echo "Applications: $total, all Synced and Healthy"
else
  attention=1
  echo "Applications: $total, ${#pending[@]} not Synced and Healthy: ${pending[*]}"
fi

state() { # APPLICATION -> "Healthy", the state, or "off"
  local found health
  found=$(NAME=$1 yq -p json -oy '[.items[] | select(.metadata.name == strenv(NAME))] | length' <<<"$apps")
  if [ "$found" = 0 ]; then
    echo off
    return
  fi
  health=$(NAME=$1 yq -p json -oy '[.items[] | select(.metadata.name == strenv(NAME))] | .[0].status.health.status' <<<"$apps")
  case $health in '' | null) echo '?' ;; *) echo "$health" ;; esac
}
if [ "$(state forgejo)" = off ]; then
  echo "Forge:        off (no Application forgejo)"
  exit "$attention"
fi
line="forgejo $(state forgejo), runner $(state forgejo-runner), buildkit $(state buildkit)"
echo "Forge:        $line"

# The runner's pods: with KEDA (the default), the warm runners (a StatefulSet, from 0 pods while the
# queue is empty) and the fresh pods (Jobs, one per waiting `fresh` job); without it, the fallback
# CronJob's (Jobs). The last job's end is known from the Jobs only (fresh pods, CronJob).
runner=$(k --namespace forgejo-runner get pods -o json 2>/dev/null \
  | yq -p json -oy '[.items[] | select(.status.phase == "Running")] | length' 2>/dev/null || echo 0)
runner_jobs=$(k --namespace forgejo-runner get jobs.batch -o json 2>/dev/null || echo '{"items": []}')
last_runner=$(yq -p json -oy '[.items[] | select((.status.succeeded // 0) > 0) | .status.completionTime] | sort | .[-1] // ""' \
  <<<"$runner_jobs" 2>/dev/null || true)
failed_runner=$(yq -p json -oy '[.items[] | select((.status.failed // 0) > 0)] | length' <<<"$runner_jobs" 2>/dev/null || echo 0)
if [ "${runner:-0}" -gt 0 ]; then
  echo "Runner:       connected, $runner pod(s) waiting for a job or running one${last_runner:+ (last fresh-pod job ended $(age "$last_runner"))}"
elif [ -n "$last_runner" ]; then
  echo "Runner:       no pod right now (one starts when a job waits); last fresh-pod job ended $(age "$last_runner")"
elif [ "${failed_runner:-0}" -gt 0 ]; then
  echo "Runner:       no pod right now, and $failed_runner runner Job(s) failed: kubectl -n forgejo-runner get jobs,pods"
  attention=1
else
  # Finished Jobs are deleted an hour after they end, and the warm runners leave none.
  echo "Runner:       no pod right now (one starts when a job waits), no fresh-pod job ended within the last hour"
fi

# The last successful Job of each CronJob of the forge's namespace.
jobs=$(k --namespace forgejo get jobs -o json 2>/dev/null || echo '{"items": []}')
last() { # CRONJOB -> completion time of its last successful Job, or nothing
  CRON=$1 yq -p json -oy '[.items[]
      | select((.metadata.ownerReferences // [] | map(select(.kind == "CronJob" and .name == strenv(CRON))) | length > 0)
        or (.metadata.name | test("^" + strenv(CRON) + "-(manual-)?[0-9]+$")))
      | select((.status.succeeded // 0) > 0)]
    | sort_by(.status.completionTime) | .[] | .status.completionTime' <<<"$jobs" | tail -n 1
}
if [ "$(state forge-config)" = off ]; then
  echo "Accounts:     off (no Application forge-config)"
else
  time=$(last forge-config)
  if [ -n "$time" ]; then
    echo "Accounts:     last applied $(age "$time")"
  else
    echo "Accounts:     never applied yet"
  fi
fi
echo "Backup:       not set up"
exit "$attention"
