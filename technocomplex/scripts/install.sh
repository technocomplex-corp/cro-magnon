#!/usr/bin/env bash
# technocomplex install, run in the toolbox (kubectl, helm, yq, git, sops).
#
# Usage: install.sh INSTANCE_DIR FACTORY_CLONE SCRATCH_DIR
#
#   INSTANCE_DIR   the instance repository (read-only)
#   FACTORY_CLONE  the ai-factory clone of the command (read-only)
#   SCRATCH_DIR    a writable, empty directory, removed by the caller
#
# Environment: KUBECONFIG; TECHNOCOMPLEX_CONTEXT (the kubeconfig context, empty for the current
# one); TECHNOCOMPLEX_DRY_RUN (non-empty: say what would be done, change nothing);
# TECHNOCOMPLEX_WAIT_TIMEOUT (seconds to wait for the Applications, 0: do not wait).
#
# It covers today's bootstrap (docs/bootstrap.md), step 2 of the migration to the three layers:
#   1. renders the instance's root application from INSTANCE_DIR/bootstrap (a kustomization,
#      read with the ai-factory files it references on GitHub), or takes ai-factory's generic
#      bootstrap/root-app.yaml when the instance has none;
#   2. fetches ai-factory at the root application's revision, and renders its apps/ chart with
#      the root application's parameters, to install Argo CD exactly as its Application does;
#   3. creates what is missing, and only that: the Argo CD namespace; the sops-age Secret and the
#      repository credentials the instance keeps SOPS-encrypted under bootstrap/, while the
#      instance uses SOPS; the Argo CD release; each resource of the rendered bootstrap;
#   4. waits until every Application is Synced and Healthy.
# Anything that exists is left as it is: Argo CD manages it, its own release included.
# Literal $ARGOCD_APP_* and $factory/$infra strings of Argo CD, never expanded here:
# shellcheck disable=SC2016
set -euo pipefail

instance=$1 factory_clone=$2 scratch=$3
dry_run=${TECHNOCOMPLEX_DRY_RUN:-}
wait_timeout=${TECHNOCOMPLEX_WAIT_TIMEOUT:-900}
context=${TECHNOCOMPLEX_CONTEXT:-}

fail() {
  echo "error: $*" >&2
  exit 1
}
step() { printf '==> %s\n' "$*"; }
# What is done, or would be done with --dry-run. Counts the changes.
changes=0
act() {
  changes=$((changes + 1))
  if [ -n "$dry_run" ]; then
    printf '    would %s\n' "$*"
  else
    printf '    %s\n' "$*"
  fi
}
keep() { printf '    ok: %s\n' "$*"; }

k() { kubectl ${context:+--context "$context"} "$@"; }
h() { helm ${context:+--kube-context "$context"} "$@"; }

# Whether a resource exists. NotFound, and a kind the API does not know yet (the Argo CD CRDs
# before Argo CD is installed), count as missing; any other error stops.
exists() { # kind name namespace (empty for a cluster-scoped resource)
  local out
  if out=$(k get "$1" "$2" ${3:+--namespace "$3"} --ignore-not-found -o name 2>&1); then
    [ -n "$out" ]
    return
  fi
  case $out in
    *"doesn't have a resource type"* | *"the server could not find the requested resource"*) return 1 ;;
  esac
  fail "cannot read $1 $2 from the cluster: $out"
}

# --- 0. The cluster ---------------------------------------------------------------------------

step "Cluster"
k --request-timeout 15s get --raw /readyz >/dev/null 2>&1 \
  || fail "the Kubernetes API does not answer (KUBECONFIG=$KUBECONFIG${context:+, context $context}): see technocomplex doctor"
keep "the Kubernetes API answers (context ${context:-$(k config current-context 2>/dev/null || echo '?')})"

# --- 1. The root application ------------------------------------------------------------------

step "Root application"
bootstrap=$scratch/bootstrap.yaml
if [ -f "$instance/bootstrap/kustomization.yaml" ]; then
  k kustomize "$instance/bootstrap" >"$bootstrap" \
    || fail "cannot render $instance/bootstrap (kubectl kustomize); it reads ai-factory from GitHub"
  keep "rendered from the instance repository's bootstrap/"
else
  cp "$factory_clone/bootstrap/root-app.yaml" "$bootstrap"
  keep "the instance has no bootstrap/kustomization.yaml: ai-factory's generic bootstrap/root-app.yaml"
fi
root=$scratch/root.yaml
yq eval 'select(.kind == "Application" and .metadata.name == "root")' "$bootstrap" >"$root"
if [ ! -s "$root" ] || [ "$(yq eval-all '[.] | length' "$root")" != 1 ]; then
  fail "the bootstrap must hold exactly one Application named root"
fi
root_repo=$(yq eval '.spec.source.repoURL // ""' "$root")
root_revision=$(yq eval '.spec.source.targetRevision // ""' "$root")
root_path=$(yq eval '.spec.source.path // ""' "$root")
if [ -z "$root_repo" ] || [ -z "$root_revision" ] || [ -z "$root_path" ]; then
  fail "the root Application needs spec.source.repoURL, targetRevision and path"
fi
[ "$(yq eval '.spec.source.helm.valueFiles // [] | length' "$root")" = 0 ] \
  || fail "the root Application has helm.valueFiles, which install does not read yet"
keep "ai-factory $root_repo at $root_revision, path $root_path"

# --- 2. ai-factory at that revision, and the Argo CD release it describes ----------------------

step "Argo CD as its Application describes it"
factory=$scratch/ai-factory
git init --quiet "$factory"
git -C "$factory" fetch --quiet --depth 1 "$root_repo" "$root_revision" </dev/null \
  || fail "cannot fetch $root_revision of $root_repo"
git -C "$factory" -c advice.detachedHead=false checkout --quiet FETCH_HEAD
keep "fetched ai-factory $root_revision ($(git -C "$factory" rev-parse --short HEAD))"

# The root application's Helm parameters, with the build environment Argo CD substitutes.
helm_args=()
# The value last: it may be empty, and read merges empty fields separated by tabs.
while IFS=$'\t' read -r name force value; do
  [ -n "$name" ] || continue
  value=${value//'$ARGOCD_APP_SOURCE_REPO_URL'/$root_repo}
  value=${value//'$ARGOCD_APP_SOURCE_TARGET_REVISION'/$root_revision}
  value=${value//'$ARGOCD_APP_SOURCE_PATH'/$root_path}
  value=${value//'$ARGOCD_APP_NAME'/root}
  value=${value//'$ARGOCD_APP_NAMESPACE'/$(yq eval '.metadata.namespace // "argocd"' "$root")}
  # helm --set splits on commas.
  value=${value//,/\\,}
  if [ "$force" = true ]; then
    helm_args+=(--set-string "$name=$value")
  else
    helm_args+=(--set "$name=$value")
  fi
done < <(yq eval '.spec.source.helm.parameters // [] | .[] | [.name, .forceString // false, .value // ""] | @tsv' "$root")
if [ "$(yq eval '.spec.source.helm.valuesObject // "" | tag' "$root")" = '!!map' ]; then
  yq eval '.spec.source.helm.valuesObject' "$root" >"$scratch/root-values-object.yaml"
  helm_args+=(--values "$scratch/root-values-object.yaml")
fi
if [ -n "$(yq eval '.spec.source.helm.values // ""' "$root")" ]; then
  yq eval '.spec.source.helm.values' "$root" >"$scratch/root-values.yaml"
  helm_args+=(--values "$scratch/root-values.yaml")
fi
helm template root "$factory/$root_path" --namespace argocd "${helm_args[@]}" >"$scratch/apps.yaml" \
  || fail "cannot render the $root_path chart of ai-factory $root_revision"
argocd_app=$scratch/argocd-app.yaml
yq eval 'select(.kind == "Application" and .metadata.name == "argocd")' "$scratch/apps.yaml" >"$argocd_app"
[ -s "$argocd_app" ] || fail "ai-factory $root_revision renders no argocd Application"
chart_source='.spec.sources[] | select(has("chart"))'
chart_repo=$(yq eval "$chart_source | .repoURL" "$argocd_app")
chart_name=$(yq eval "$chart_source | .chart" "$argocd_app")
chart_version=$(yq eval "$chart_source | .targetRevision" "$argocd_app")
release=$(yq eval "$chart_source | .helm.releaseName // \"argocd\"" "$argocd_app")
namespace=$(yq eval '.spec.destination.namespace' "$argocd_app")
infra_repo=$(yq eval '.spec.sources[] | select(.ref == "infra") | .repoURL' "$argocd_app")
# The value files, in order: $factory/ is ai-factory at the revision, $infra/ the instance
# repository. Missing files are skipped, as Argo CD does (ignoreMissingValueFiles).
values_args=()
while IFS= read -r file; do
  case $file in
    '$factory/'*) path=$factory/${file#'$factory/'} ;;
    '$infra/'*) path=$instance/${file#'$infra/'} ;;
    *) fail "unexpected value file of the argocd Application: $file" ;;
  esac
  if [ -f "$path" ]; then
    values_args+=(--values "$path")
    keep "values: $file"
  fi
done < <(yq eval "$chart_source | .helm.valueFiles // [] | .[]" "$argocd_app")
keep "chart $chart_name $chart_version from $chart_repo, release $release in namespace $namespace"

# --- 3. What is missing -----------------------------------------------------------------------

step "Namespace $namespace"
if exists namespace "$namespace" ''; then
  keep "namespace $namespace exists"
else
  act "create the namespace $namespace"
  [ -n "$dry_run" ] || k create namespace "$namespace" >/dev/null
fi

# The age key, asked once, when something needs it; never written to disk.
age_key=''
ask_age_key() {
  [ -z "$age_key" ] || return 0
  if [ -t 0 ]; then
    printf 'Private age key of the instance (AGE-SECRET-KEY-1..., not shown): ' >&2
  fi
  IFS= read -r -s age_key || [ -n "$age_key" ] || fail "no age key given: nothing more was changed"
  [ ! -t 0 ] || echo >&2
  [[ $age_key =~ ^AGE-SECRET-KEY-1[0-9A-Z]+$ ]] || fail "this is not an age private key (AGE-SECRET-KEY-1...)"
}

# The instance uses SOPS while it has a .sops.yaml (until step 5 of the migration).
if [ -f "$instance/.sops.yaml" ]; then
  step "SOPS: the age key of Argo CD, and the repository credentials kept encrypted"
  if exists secret sops-age "$namespace"; then
    keep "Secret $namespace/sops-age exists"
  else
    act "create the Secret $namespace/sops-age with the age key (asked now)"
    if [ -z "$dry_run" ]; then
      ask_age_key
      printf '%s\n' "$age_key" \
        | k --namespace "$namespace" create secret generic sops-age --from-file=keys.txt=/dev/stdin >/dev/null
    fi
  fi
  # SOPS leaves metadata in plaintext: the kind, name and label are readable before decryption.
  while IFS= read -r -d '' file; do
    [ "$(yq eval '.kind == "Secret" and .metadata.labels["argocd.argoproj.io/secret-type"] == "repository"' "$file" 2>/dev/null)" = true ] \
      || continue
    name=$(yq eval '.metadata.name' "$file")
    ns=$(yq eval ".metadata.namespace // \"$namespace\"" "$file")
    if exists secret "$name" "$ns"; then
      keep "repository credentials $ns/$name exist (backup: ${file#"$instance"/})"
    else
      act "restore the repository credentials $ns/$name from ${file#"$instance"/} (age key asked now)"
      if [ -z "$dry_run" ]; then
        ask_age_key
        SOPS_AGE_KEY=$age_key sops decrypt "$file" | k --namespace "$ns" apply -f - >/dev/null \
          || fail "cannot decrypt and apply ${file#"$instance"/}"
      fi
    fi
  done < <(find "$instance/bootstrap" -name '*.sops.yaml' -type f -print0 2>/dev/null | LC_ALL=C sort -z)
fi

# A repository URL without a trailing slash or `.git`, to compare two spellings.
normalize_url() {
  local url=${1%/}
  printf '%s' "${url%.git}"
}

# Argo CD must be able to read a private instance repository: a repository Secret with its URL,
# or a credential template (repo-creds) whose URL is a prefix of it, as Argo CD matches them.
if [ -n "$infra_repo" ] && [[ $infra_repo != https://* ]]; then
  found=0
  if exists namespace "$namespace" ''; then
    while IFS=$'\t' read -r type url; do
      case $type in
        repository) [ "$(normalize_url "$url")" != "$(normalize_url "$infra_repo")" ] || found=1 ;;
        repo-creds) [[ $infra_repo != "$url"* ]] || found=1 ;;
      esac
    done < <(k --namespace "$namespace" get secrets -o json \
      -l 'argocd.argoproj.io/secret-type in (repository,repo-creds)' \
      | yq eval -p json '.items[] | select(.data.url)
        | [.metadata.labels["argocd.argoproj.io/secret-type"], (.data.url | @base64d)] | @tsv')
  fi
  if [ "$found" = 1 ]; then
    keep "Argo CD has credentials for $infra_repo"
  elif [ -n "$dry_run" ] && [ "$changes" -gt 0 ]; then
    keep "credentials for $infra_repo: to check once the steps above are done"
  else
    fail "Argo CD has no credentials for the instance repository $infra_repo: create its repository
Secret (docs/bootstrap.md, step 0), then run technocomplex install again."
  fi
fi

step "Argo CD release"
if [ -n "$(h --namespace "$namespace" list --all --filter "^${release}\$" -q 2>/dev/null)" ]; then
  keep "Helm release $namespace/$release exists: Argo CD manages it, it is left as it is"
else
  act "helm install $release $chart_name $chart_version from $chart_repo in $namespace"
  if [ -z "$dry_run" ]; then
    h install "$release" "$chart_name" --repo "$chart_repo" --version "$chart_version" \
      --namespace "$namespace" "${values_args[@]}"
    k --namespace "$namespace" rollout status deployment argocd-repo-server --timeout 10m
    k --namespace "$namespace" rollout status deployment argocd-server --timeout 10m
  fi
fi

step "Bootstrap resources"
# An empty group or namespace is written `-`, which no group or namespace can be: read merges
# empty fields separated by tabs.
while IFS=$'\t' read -r kind group name ns; do
  [ -n "$kind" ] || continue
  [ "$group" != - ] || group=''
  [ "$ns" != - ] || ns=''
  if exists "$kind${group:+.$group}" "$name" "$ns"; then
    keep "$kind ${ns:+$ns/}$name exists: Argo CD manages it, it is left as it is"
  else
    act "apply $kind ${ns:+$ns/}$name"
    if [ -z "$dry_run" ]; then
      yq eval "select(.kind == \"$kind\" and .metadata.name == \"$name\" and (.metadata.namespace // \"\") == \"$ns\")" "$bootstrap" \
        | k apply -f - >/dev/null
    fi
  fi
done < <(yq eval 'select(.kind != null)
  | [.kind, (.apiVersion | select(test("/")) | sub("/.*$"; "")) // "-", .metadata.name, .metadata.namespace // "-"]
  | @tsv' "$bootstrap")

# --- 4. Wait ----------------------------------------------------------------------------------

if [ -n "$dry_run" ]; then
  if [ "$changes" = 0 ]; then
    echo "Dry run: nothing to change, the factory is installed."
  else
    echo "Dry run: $changes change(s) above would be made. Nothing was changed."
  fi
  exit 0
fi
if [ "$wait_timeout" != 0 ]; then
  step "Applications (up to ${wait_timeout}s)"
  deadline=$((SECONDS + wait_timeout))
  while :; do
    pending=$(k --namespace "$namespace" get applications.argoproj.io -o json 2>&1 \
      | yq eval -p json '.items[]
        | select(.status.sync.status != "Synced" or .status.health.status != "Healthy")
        | .metadata.name + " (" + (.status.sync.status // "?") + ", " + (.status.health.status // "?") + ")"' 2>&1) \
      || pending="cannot list the Applications: $pending"
    if [ -z "$pending" ]; then
      keep "every Application is Synced and Healthy"
      break
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      printf '%s\n' "$pending" | sed 's/^/    not ready: /' >&2
      fail "some Applications are not Synced and Healthy after ${wait_timeout}s (kubectl -n $namespace get applications)"
    fi
    sleep 10
  done
fi
if [ "$changes" = 0 ]; then
  echo "Nothing changed: the factory was already installed."
else
  echo "Done: $changes change(s) made."
fi
