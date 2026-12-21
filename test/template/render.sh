#!/usr/bin/env bash
# Generates projects from the template, as `copier copy` does, and validates their chart and
# workflows. Needs copier, helm, kubeconform and git.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

generate() { # name, then copier --data arguments
  local name=$1; shift
  echo "==> $name"
  copier copy --quiet --defaults --vcs-ref HEAD \
    --data name="$name" --data description="A \"quoted\" test: project" --data owner=Example-Org \
    "$@" "$root" "$work/$name"
  local out="$work/$name.yaml"
  helm lint --strict --quiet "$work/$name/chart" --set image.repository=example/app
  helm template "$name" "$work/$name/chart" --namespace "$name" --set ingress.host=app.example.com \
    --set image.repository=example/app >"$out"
  kubeconform -strict -summary "$out"
  # Placeholders the generator should have replaced.
  if grep -rnE '\[\[|\{%|_copier' "$work/$name" --include='*' --exclude='.copier-answers.yml'; then
    echo "FAIL: unrendered template in $name" >&2; exit 1
  fi
  grep -qE 'uses: .*/project-checks\.yaml@[0-9a-f]{40}$' "$work/$name/.github/workflows/checks.yaml" ||
    { echo "FAIL: the shared workflow is not pinned to a commit" >&2; exit 1; }
}

expect() { # project, kind, count
  local n; n=$(grep -c "^kind: $2\$" "$work/$1.yaml" || true)
  [ "$n" = "$3" ] || { echo "FAIL: $1 renders $n $2, expected $3" >&2; exit 1; }
}

generate stateless
expect stateless PersistentVolumeClaim 0
expect stateless Ingress 1
[ ! -e "$work/stateless/LICENSE" ] || { echo "FAIL: a license nobody chose" >&2; exit 1; }
generate stateful --data license=MIT --data persistence=true --data builds_image=false --data port=9000
expect stateful PersistentVolumeClaim 1
grep -qE '^Copyright \(c\) 20[0-9]{2} Example-Org$' "$work/stateful/LICENSE" || { echo "FAIL: wrong license" >&2; exit 1; }
grep -q 'type: Recreate' "$work/stateful.yaml" || { echo "FAIL: stateful must not run two pods" >&2; exit 1; }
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
refuse "own workflow" 'echo "name: checks" > .github/workflows/checks.yaml'
refuse "moving workflow" 'sed -i "s/@[0-9a-f]*$/@main/" .github/workflows/release.yaml'

echo "OK: generated projects are valid"
