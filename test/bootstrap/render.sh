#!/usr/bin/env bash
# Render every manifest of the bootstrap and validate it offline-style with kubeconform, then
# check the pod templates for the API server's rules that schemas do not carry
# (test/lib/pod_rules.py: a container name used twice in a pod, ...).
#
# Requires: helm, yq (v4), kubeconform, python3. Needs network access to the chart repositories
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
# Every application turned on, with External Secrets.
all_on=()
for name in $(yq '.applications | keys | .[]' "$root/apps/values.yaml"); do
  all_on+=(--set "applications.$name.enabled=true")
done
helm template root "$root/apps" --namespace argocd --set infra.enabled=true \
  "${all_on[@]}" > "$out/apps-all.yaml"
helm template root "$root/apps" --namespace argocd --set infra.enabled=true \
  --set externalSecrets.enabled=true "${all_on[@]}" > "$out/apps-external-secrets.yaml"
kubeconform "${kubeconform_args[@]}" "$out/apps.yaml" "$out/apps-infra.yaml" \
  "$out/apps-all.yaml" "$out/apps-external-secrets.yaml"
for name in $(yq '.applications | to_entries | .[] | select(.value.externalSecrets) | .key' "$root/apps/values.yaml"); do
  yq -e "select(.metadata.name == \"$name\") | .spec.sources[] | select(.path == \"charts/component-secrets\")" \
    "$out/apps-external-secrets.yaml" > /dev/null \
    || { echo "FAIL: $name has no component-secrets source with External Secrets on" >&2; exit 1; }
done
if yq -e '.spec.sources[] | select(.path == "charts/component-secrets")' "$out/apps-all.yaml" > /dev/null 2>&1; then
  echo "FAIL: a component-secrets source is rendered with External Secrets off" >&2
  exit 1
fi

echo "==> Applications"
# As Argo CD passes the cluster's API versions to Helm: content that renders only with the
# monitoring stack's custom resources (alert rules) is rendered and validated too.
api_versions=(--api-versions operator.victoriametrics.com/v1beta1/VMRule)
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
    helm template "$release" "${chart_ref[@]}" --version "$version" "${api_versions[@]}" \
      --namespace "$namespace" --include-crds ${values[@]+"${values[@]}"} > "$out/$name.yaml"
  else
    path="$(yq '.path' <<<"$app")"
    echo "--> $name: $path"
    helm template "$release" "$root/$path" --namespace "$namespace" --include-crds "${api_versions[@]}" \
      ${values[@]+"${values[@]}"} > "$out/$name.yaml"
  fi
  kubeconform "${kubeconform_args[@]}" "$out/$name.yaml"

  # Its ExternalSecrets, for a component that can take its Secrets from a secret store.
  if [[ "$(yq '.externalSecrets == true' <<<"$app")" == "true" ]]; then
    echo "--> $name: charts/component-secrets"
    helm lint --strict "$root/charts/component-secrets" \
      --values "$root/values/$name/external-secrets.yaml" > /dev/null
    helm template "$release-secrets" "$root/charts/component-secrets" --namespace "$namespace" \
      --values "$root/values/$name/external-secrets.yaml" > "$out/$name-secrets.yaml"
    [[ "$(yq -N 'select(.kind == "ExternalSecret") | .kind' "$out/$name-secrets.yaml" | wc -l)" -gt 0 ]] \
      || { echo "FAIL: values/$name/external-secrets.yaml renders no ExternalSecret" >&2; exit 1; }
    kubeconform "${kubeconform_args[@]}" "$out/$name-secrets.yaml"
  fi
done

echo "==> Pod templates"
python3 "$root/test/lib/pod_rules.py" --self-test
for file in "$out"/*.yaml; do
  yq -o=json -I=0 '.' "$file"
done > "$out/all.json"
python3 "$root/test/lib/pod_rules.py" "$out/all.json"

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
