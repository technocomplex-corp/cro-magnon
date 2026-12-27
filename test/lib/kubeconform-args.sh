# shellcheck shell=bash
# kubeconform for the render checks (sourced by test/bootstrap/render.sh and test/forge/check.sh),
# so that they validate against the same schemas: `kubeconform_check FILE...`.
#
# The schemas are fetched first with curl, with retries, into a local directory, from sources
# pinned to a commit: the Kubernetes schemas (yannh/kubernetes-json-schema) and the custom
# resources' (datreeio/CRDs-catalog). kubeconform then reads them locally, so that a flaky
# raw.githubusercontent.com fails no check; a schema that could not be fetched falls back to
# the same pinned URLs, and a resource with no schema anywhere still fails, as before.
# KUBECONFORM_SCHEMAS keeps the directory between runs (default: a new temporary directory).

# Pinned commits of the two schema catalogs.
kubeconform_k8s_ref=d1c4696e4196b30341bd6831f1eaead0585ce936
kubeconform_crd_ref=d2e317b7e8745be8edec578f8fab731be1a4a345
kubeconform_k8s_url="https://raw.githubusercontent.com/yannh/kubernetes-json-schema/$kubeconform_k8s_ref/master-standalone-strict"
kubeconform_crd_url="https://raw.githubusercontent.com/datreeio/CRDs-catalog/$kubeconform_crd_ref"
kubeconform_schemas=${KUBECONFORM_SCHEMAS:-$(mktemp -d)}
mkdir -p "$kubeconform_schemas/k8s" "$kubeconform_schemas/crd"

# shellcheck disable=SC2034 # used by the scripts that source this file
kubeconform_args=(
  -strict
  -summary
  # The default schema catalog has no schema for CRDs themselves.
  -skip CustomResourceDefinition
  # Fetched by kubeconform_fetch; then the same pinned sources over the network.
  -schema-location "$kubeconform_schemas/k8s/{{.ResourceKind}}{{.KindSuffix}}.json"
  -schema-location "$kubeconform_schemas/crd/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
  -schema-location "$kubeconform_k8s_url/{{.ResourceKind}}{{.KindSuffix}}.json"
  -schema-location "$kubeconform_crd_url/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
)

# URL into FILE: done on 200, given up on 404 (no such schema), retried on anything else (a
# network error, a 429 or 5xx of raw.githubusercontent.com).
kubeconform_get() {
  local code attempt
  for attempt in 1 2 3 4 5 6; do
    code=$(curl -sSL -o "$2.part" -w '%{http_code}' --max-time 30 "$1" 2>/dev/null) || code=000
    case $code in
      200) mv "$2.part" "$2"; return 0 ;;
      404) rm -f "$2.part"; : >"$2.missing"; return 0 ;;
    esac
    sleep $((attempt * 2))
  done
  rm -f "$2.part"
  echo "warning: could not fetch $1 (last answer $code): kubeconform tries it once more" >&2
}

# Fetch the schemas of every kind in FILE..., each once, with retries. A schema missing from a
# catalog (404) is expected: a core kind has none in the CRD catalog, and the reverse.
kubeconform_fetch() {
  local api kind group version suffix path url
  while read -r api kind; do
    case $kind in '' | null | CustomResourceDefinition) continue ;; esac
    case $api in
      */*) group=${api%/*} version=${api#*/} ;;
      *) group='' version=$api ;;
    esac
    # kubeconform's {{.KindSuffix}}: -<first label of the group>-<version>, or -<version>.
    suffix=-$version
    [ -z "$group" ] || suffix=-${group%%.*}-$version
    for path in "k8s/${kind,,}$suffix.json" ${group:+"crd/$group/${kind,,}_$version.json"}; do
      if [ -s "$kubeconform_schemas/$path" ] || [ -e "$kubeconform_schemas/$path.missing" ]; then continue; fi
      case $path in
        k8s/*) url=$kubeconform_k8s_url/${path#k8s/} ;;
        *) url=$kubeconform_crd_url/${path#crd/} ;;
      esac
      mkdir -p "$(dirname "$kubeconform_schemas/$path")"
      kubeconform_get "$url" "$kubeconform_schemas/$path"
    done
  done < <(yq -N '[.apiVersion, .kind] | join(" ")' "$@" | sort -u)
}

kubeconform_check() { # FILE...
  kubeconform_fetch "$@"
  kubeconform "${kubeconform_args[@]}" "$@"
}
