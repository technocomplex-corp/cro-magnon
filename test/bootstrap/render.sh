#!/usr/bin/env bash
# Render every manifest of the bootstrap and validate it offline-style with kubeconform.
#
# Requires: helm, yq (v4), kubeconform. Needs network access to the chart repositories
# and to the CRD schema catalog.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT

kubeconform_args=(
  -strict
  -summary
  # The default schema catalog has no schema for CRDs themselves.
  -skip CustomResourceDefinition
  -schema-location default
  # Schemas of custom resources (Argo CD Application, ...), pinned to a commit.
  -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/d2e317b7e8745be8edec578f8fab731be1a4a345/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
)

echo "==> Root application"
kubeconform "${kubeconform_args[@]}" "$root/bootstrap/root-app.yaml"

echo "==> App-of-apps chart"
helm lint --strict "$root/apps"
helm template root "$root/apps" --namespace argocd > "$out/apps.yaml"
helm template root "$root/apps" --namespace argocd --set infra.enabled=true > "$out/apps-infra.yaml"
kubeconform "${kubeconform_args[@]}" "$out/apps.yaml" "$out/apps-infra.yaml"

echo "==> Applications"
# Every application, even those off by default. Values an instance must provide come from
# test/bootstrap/values/<name>.yaml.
for name in $(yq '.applications | keys | .[]' "$root/apps/values.yaml"); do
  app="$(yq ".applications.\"$name\"" "$root/apps/values.yaml")"
  namespace="$(yq '.namespace' <<<"$app")"
  release="$(yq ".releaseName // \"$name\"" <<<"$app")"
  values=()
  if [[ -f "$root/values/$name/values.yaml" ]]; then
    values=(--values "$root/values/$name/values.yaml")
  fi
  if [[ -f "$root/test/bootstrap/values/$name.yaml" ]]; then
    values+=(--values "$root/test/bootstrap/values/$name.yaml")
  fi

  if [[ "$(yq '.chart != null' <<<"$app")" == "true" ]]; then
    repo="$(yq '.chart.repoURL' <<<"$app")"
    chart="$(yq '.chart.name' <<<"$app")"
    version="$(yq '.chart.version' <<<"$app")"
    echo "--> $name: $chart $version from $repo"
    # A repoURL without a scheme is an OCI registry (Argo CD's convention).
    if [[ "$repo" == *://* ]]; then
      chart_ref=("$chart" --repo "$repo")
    else
      chart_ref=("oci://$repo/$chart")
    fi
    helm template "$release" "${chart_ref[@]}" --version "$version" \
      --namespace "$namespace" --include-crds ${values[@]+"${values[@]}"} > "$out/$name.yaml"
  else
    path="$(yq '.path' <<<"$app")"
    echo "--> $name: $path"
    helm template "$release" "$root/$path" --namespace "$namespace" --include-crds \
      ${values[@]+"${values[@]}"} > "$out/$name.yaml"
  fi
  kubeconform "${kubeconform_args[@]}" "$out/$name.yaml"
done

echo "==> Image versions"
# Every image must carry an explicit tag or digest, never `latest`.
images="$(yq -N '.. | select(has("image")) | .image | select(tag == "!!str")' "$out"/*.yaml | sort -u)"
printf '%s\n' "$images" | sed 's/^/    /'
bad="$(printf '%s\n' "$images" \
  | grep -E -e ':latest(@|$)' -e '^[^@]*/[^/:@]+$' -e '^[^/:@]+$' || true)"
if [[ -n "$bad" ]]; then
  echo "FAIL: images without a pinned version:" >&2
  printf '%s\n' "$bad" >&2
  exit 1
fi

echo "OK: all manifests rendered and valid"
