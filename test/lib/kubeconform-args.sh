# shellcheck shell=bash
# Arguments of kubeconform shared by the render checks (sourced by test/bootstrap/render.sh and
# test/forge/check.sh), so that they validate against the same schemas.
# shellcheck disable=SC2034 # used by the scripts that source this file
kubeconform_args=(
  -strict
  -summary
  # The default schema catalog has no schema for CRDs themselves.
  -skip CustomResourceDefinition
  -schema-location default
  # Schemas of custom resources (Argo CD Application, ...), pinned to a commit.
  -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/d2e317b7e8745be8edec578f8fab731be1a4a345/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
)
