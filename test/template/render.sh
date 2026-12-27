#!/usr/bin/env bash
# Generates projects from the template, as `copier copy` does, and validates their chart and
# workflows. Needs copier, helm, kubeconform and git.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Argo CD passes the cluster's API versions; the factory's cluster has the VictoriaMetrics operator.
vmrule=operator.victoriametrics.com/v1beta1/VMRule

generate() { # name, then copier --data arguments
  local name=$1; shift
  echo "==> $name"
  copier copy --quiet --defaults --vcs-ref HEAD \
    --data name="$name" --data description="A \"quoted\" test: project" --data owner=Example-Org \
    "$@" "$root" "$work/$name"
  local out="$work/$name.yaml"
  # The chart's own values, as project-checks renders them: a generated project passes as is.
  helm lint --strict --quiet "$work/$name/chart"
  helm template "$name" "$work/$name/chart" --namespace "$name" --set ingress.host=app.example.com \
    --api-versions "$vmrule" >"$out"
  # The alert rules are a VictoriaMetrics custom resource: its schema comes from the CRD catalog,
  # pinned to the same commit as test/bootstrap/render.sh.
  kubeconform -strict -summary -schema-location default \
    -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/d2e317b7e8745be8edec578f8fab731be1a4a345/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
    "$out"
  # Placeholders the generator should have replaced.
  if grep -rnE '\[\[|\{%|_copier' "$work/$name" --include='*' --exclude='.copier-answers.yml'; then
    echo "FAIL: unrendered template in $name" >&2; exit 1
  fi
  grep -qE 'uses: .*/project-checks\.yaml@[0-9a-f]{40}$' "$work/$name/.forgejo/workflows/checks.yaml" ||
    { echo "FAIL: the shared workflow is not pinned to a commit" >&2; exit 1; }
}

expect() { # project, kind, count
  local n; n=$(grep -c "^kind: $2\$" "$work/$1.yaml" || true)
  [ "$n" = "$3" ] || { echo "FAIL: $1 renders $n $2, expected $3" >&2; exit 1; }
}

alerts() { # project, then the alerts it must have, in order
  local got; got=$(grep -oE '^ +- alert: [A-Za-z]+' "$work/$1.yaml" | awk '{print $3}' | paste -sd' ')
  [ "$got" = "${*:2}" ] || { echo "FAIL: $1 has the alerts '$got', expected '${*:2}'" >&2; exit 1; }
}

generate stateless
expect stateless PersistentVolumeClaim 0
expect stateless Ingress 1
expect stateless VMRule 1
alerts stateless CrashLooping Unavailable HTTPErrors
grep -q 'runbook_url: "https://github.com/Example-Org/stateless/blob/main/docs/runbook.md#crashlooping"' "$work/stateless.yaml" ||
  { echo "FAIL: the alerts do not link the runbook" >&2; exit 1; }
# Projects generated before the alerts keep their own values.yaml: the rules must not need it.
sed -i '/^alerts:/,/^$/d' "$work/stateless/chart/values.yaml"
helm template stateless "$work/stateless/chart" --namespace stateless --api-versions "$vmrule" >"$work/old.yaml"
grep -q 'for: 5m' "$work/old.yaml" && ! grep -q runbook_url "$work/old.yaml" ||
  { echo "FAIL: the alerts need values an older project does not have" >&2; exit 1; }
helm template stateless "$work/stateless/chart" --api-versions "$vmrule" --set alerts.enabled=false >"$work/off.yaml"
helm template stateless "$work/stateless/chart" >"$work/no-operator.yaml"
expect stateless ExternalSecret 0
# A project that declares a secret from the factory's secret store.
helm template stateless "$work/stateless/chart" --namespace stateless \
  --set externalSecrets.stateless-secrets.store=projects \
  --set externalSecrets.stateless-secrets.data.DATABASE_URL=STATELESS_DATABASE_URL >"$work/es.yaml"
kubeconform -strict -summary -schema-location default \
  -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/d2e317b7e8745be8edec578f8fab731be1a4a345/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
  "$work/es.yaml"
grep -q 'key: "STATELESS_DATABASE_URL"' "$work/es.yaml" ||
  { echo "FAIL: the ExternalSecret does not read the declared key" >&2; exit 1; }
if helm template stateless "$work/stateless/chart" \
  --set externalSecrets.x.data.A=B >/dev/null 2>&1; then
  echo "FAIL: an ExternalSecret without a store was accepted" >&2; exit 1
fi
for off in off no-operator; do
  ! grep -q '^kind: VMRule' "$work/$off.yaml" || { echo "FAIL: $off still renders the rules" >&2; exit 1; }
done
[ ! -e "$work/stateless/LICENSE" ] || { echo "FAIL: a license nobody chose" >&2; exit 1; }
generate stateful --data license=MIT --data persistence=true --data builds_image=false --data port=9000 \
  --data image=docker.io/library/nginx --data image_tag=1.29.0
expect stateful PersistentVolumeClaim 1
alerts stateful CrashLooping Unavailable HTTPErrors VolumeFull
grep -qE '^Copyright \(c\) 20[0-9]{2} Example-Org$' "$work/stateful/LICENSE" || { echo "FAIL: wrong license" >&2; exit 1; }
grep -q 'type: Recreate' "$work/stateful.yaml" || { echo "FAIL: stateful must not run two pods" >&2; exit 1; }
grep -q 'image: "docker.io/library/nginx:1.29.0"' "$work/stateful.yaml" ||
  { echo "FAIL: a third-party image does not run the tag given at creation" >&2; exit 1; }
grep -q 'image: "ghcr.io/example-org/stateless:' "$work/stateless.yaml" ||
  { echo "FAIL: a project that builds its image does not run it" >&2; exit 1; }
for bad in "--data image_tag=1.0" "--data image=docker.io/library/nginx --data image_tag=latest" \
  "--data image=nginx:1.0 --data image_tag=1.0"; do
  # shellcheck disable=SC2086 # one string per case, split on purpose
  if copier copy --quiet --defaults --vcs-ref HEAD --data name=x --data description=x --data owner=x \
    --data builds_image=false $bad "$root" "$work/bad" 2>/dev/null; then
    echo "FAIL: a third-party image accepted with: $bad" >&2; exit 1
  fi
  rm -rf "$work/bad"
done
if copier copy --quiet --defaults --vcs-ref HEAD --data name=Bad_Name --data description=x --data owner=x "$root" "$work/bad" 2>/dev/null; then
  echo "FAIL: an invalid name was accepted" >&2; exit 1
fi

echo "==> template/check.sh"
check() { "$root/template/check.sh" "$@" >"$work/check.log"; }
check "$work/stateless" || { cat "$work/check.log"; echo "FAIL: a fresh project does not pass the check" >&2; exit 1; }
check "$work/stateless" v999.0.0 && grep -q '^::warning::' "$work/check.log" ||
  { echo "FAIL: no warning for an outdated project" >&2; exit 1; }
refuse() { # what, command run in a copy of the project
  rm -rf "$work/broken"; cp -r "$work/stateless" "$work/broken"
  (cd "$work/broken" && eval "$2")
  if check "$work/broken"; then echo "FAIL: accepted: $1" >&2; exit 1; fi
}
refuse "missing file" 'rm factory.yaml'
refuse "no template version" 'rm .copier-answers.yml'
refuse "other chart name" 'sed -i "s/^name: .*/name: other/" chart/Chart.yaml'
refuse "own workflow" 'echo "name: checks" > .forgejo/workflows/checks.yaml'
refuse "two commits" 'sed -i "s/factory-ref: [0-9a-f]*/factory-ref: 0123456789012345678901234567890123456789/" .forgejo/workflows/checks.yaml'
refuse "moving workflow" 'sed -i "s/@[0-9a-f]*$/@main/" .github/workflows/release.yaml'

echo "OK: generated projects are valid"
