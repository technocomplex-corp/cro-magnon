#!/usr/bin/env bash
# Holds, then gives back, Argo CD's automatic sync of an Application and of every Application that
# manages it, up the chain (docs/backup.md#automatic-sync-held): a service's Application (`forgejo`),
# the root application that renders it (`root`), and the Application that applies the root
# application, when the instance has one (its `instance-root`, which syncs the instance's
# bootstrap/ with selfHeal). Holding only the lower ones is not enough: with selfHeal, the one
# above turns their automatic sync back on within seconds.
#
# Usage: sync-hold.sh hold    APP [--dry-run]
#        sync-hold.sh release APP [--dry-run]
#        sync-hold.sh chain   APP
#
#   hold     from the top of the chain down, turns off the automatic sync of each Application, and
#            keeps its policy in its annotation technocomplex.io/held-automated (never overwritten:
#            holding twice keeps the first policy);
#   release  from the top of the chain down, puts back each kept policy (an Application whose sync
#            is on already, turned on by the one above, keeps it) and removes the annotation;
#   chain    prints the chain, from APP up.
#
# The chain: the Application that manages another is the one named by Argo CD's tracking of it,
# its annotation argocd.argoproj.io/tracking-id (`<app>:<group>/<kind>:<namespace>/<name>`) or its
# label app.kubernetes.io/instance (label tracking), when that Application exists.
#
# Run it from the owner's machine, with kubectl and yq, for example in the toolbox. Environment:
# TECHNOCOMPLEX_CONTEXT (the kubeconfig context; empty: the current one), ARGOCD_NAMESPACE (argocd).
set -euo pipefail
shopt -s inherit_errexit

context=${TECHNOCOMPLEX_CONTEXT:-}
argocd=${ARGOCD_NAMESPACE:-argocd}
kept=technocomplex.io/held-automated
fail() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '9,11p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
k() { kubectl ${context:+--context "$context"} "$@"; }

dry_run=0 args=()
for arg in "$@"; do
  case $arg in
    --dry-run) dry_run=1 ;;
    -h | --help) usage ;;
    -*) fail "unknown option $arg" ;;
    *) args+=("$arg") ;;
  esac
done
[ "${#args[@]}" = 2 ] || usage
command=${args[0]} app=${args[1]}

app_json() { k --namespace "$argocd" get applications.argoproj.io "$1" -o json 2>/dev/null; }

# The Application that manages APP_JSON (stdin), or nothing.
manager_of() {
  yq -p json '[(.metadata.annotations."argocd.argoproj.io/tracking-id" // "" | split(":") | .[0] // ""),
    (.metadata.labels."app.kubernetes.io/instance" // "")] | map(select(. != "")) | .[0] // ""'
}

# The chain, from APP up, one name per line; the Applications' JSON in $json_dir.
json_dir=$(mktemp -d)
trap 'rm -rf "$json_dir"' EXIT
chain=()
name=$app
while [ -n "$name" ]; do
  [ "${#chain[@]}" -lt 8 ] || fail "the chain of Applications above $app is too long: ${chain[*]}"
  for seen in ${chain[@]+"${chain[@]}"}; do
    [ "$seen" != "$name" ] || fail "the chain of Applications above $app loops: ${chain[*]} $name"
  done
  json=$(app_json "$name") || {
    [ "${#chain[@]}" -gt 0 ] || fail "no Application $name in namespace $argocd"
    break # A tracking label naming something else than an Application.
  }
  printf '%s\n' "$json" > "$json_dir/$name"
  chain+=("$name")
  manager=$(manager_of < "$json_dir/$name")
  [ "$manager" != "$name" ] || break
  name=$manager
done

if [ "$command" = chain ]; then
  printf '%s\n' "${chain[@]}"
  exit 0
fi

run() {
  if [ "$dry_run" = 1 ]; then echo "would run: $*"; else "$@"; fi
}
patch_app() { run k --namespace "$argocd" patch applications.argoproj.io "$1" --type merge --patch "$2"; }
automated() { app_json "$1" | yq -p json -o json -I 0 '.spec.syncPolicy.automated // ""' | sed 's/^""$//'; }
# The policy kept, or the one forge-volume.sh stop kept before it used this script.
legacy=technocomplex.io/forge-volume-automated
kept_policy() {
  app_json "$1" | KEPT=$kept LEGACY=$legacy yq -p json '.metadata.annotations[strenv(KEPT)] // .metadata.annotations[strenv(LEGACY)] // ""'
}

# From the top down.
top_down=()
for ((i = ${#chain[@]} - 1; i >= 0; i--)); do top_down+=("${chain[i]}"); done

case $command in
  hold)
    for name in "${top_down[@]}"; do
      policy=$(automated "$name")
      if [ -z "$policy" ]; then
        echo "The automatic sync of $name is off already."
        continue
      fi
      if [ -n "$(kept_policy "$name")" ]; then
        patch=$(yq -n -o json -I 0 '.spec.syncPolicy.automated = null')
      else
        patch=$(POLICY=$policy KEPT=$kept yq -n -o json -I 0 \
          '.spec.syncPolicy.automated = null | .metadata.annotations[strenv(KEPT)] = strenv(POLICY)')
      fi
      patch_app "$name" "$patch"
      [ "$dry_run" = 1 ] || echo "The automatic sync of $name is held (its policy kept in $kept)."
    done ;;

  release)
    for name in "${top_down[@]}"; do
      policy=$(kept_policy "$name")
      if [ -n "$(automated "$name")" ]; then
        # Turned on already: by the Application above, or by applying the instance's bootstrap.
        [ -z "$policy" ] || patch_app "$name" "$(KEPT=$kept LEGACY=$legacy yq -n -o json -I 0 \
          '.metadata.annotations[strenv(KEPT)] = null | .metadata.annotations[strenv(LEGACY)] = null')"
        echo "The automatic sync of $name is on."
        continue
      fi
      if [ -z "$policy" ]; then
        echo "warning: the automatic sync of $name is off and no policy was kept: left off" >&2
        continue
      fi
      patch_app "$name" "$(POLICY=$policy KEPT=$kept LEGACY=$legacy yq -n -o json -I 0 \
        '.spec.syncPolicy.automated = (strenv(POLICY) | from_json)
        | .metadata.annotations[strenv(KEPT)] = null | .metadata.annotations[strenv(LEGACY)] = null')"
      [ "$dry_run" = 1 ] || echo "The automatic sync of $name is back on ($policy)."
    done ;;

  *) usage ;;
esac
