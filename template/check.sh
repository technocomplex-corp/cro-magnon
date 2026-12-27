#!/usr/bin/env bash
# Checks that a project follows the template: required files, recorded version, shared workflows,
# consistent names. Adapting the chart or adding files is fine.
# Usage: check.sh PROJECT_DIR [LATEST_VERSION]
set -euo pipefail
cd "$1"
latest=${2:-}
errors=0
fail() { echo "::error::$1"; errors=$((errors + 1)); }

for file in factory.yaml AGENTS.md README.md renovate.json docs/runbook.md chart/Chart.yaml chart/values.yaml; do
  [ -f "$file" ] || fail "$file is missing"
done

# Top-level `key: value` of a YAML file, without quotes.
field() { [ ! -f "$2" ] || sed -n "s/^$1: *[\"']\{0,1\}\([^\"'#]*[^\"'# ]\).*/\1/p" "$2" | head -n 1; }

version=$(field _commit .copier-answers.yml)
if [ -z "$version" ] || [ -z "$(field _src_path .copier-answers.yml)" ]; then
  fail ".copier-answers.yml does not say which version of the template the project comes from"
elif [ -n "$latest" ] && [ "$version" != "$latest" ]; then
  echo "::warning::The project follows the template at $version, the latest is $latest: run \`copier update\`"
fi

name=$(field name .copier-answers.yml)
for file in factory.yaml chart/Chart.yaml; do
  [ ! -f "$file" ] || [ "$(field name "$file")" = "$name" ] ||
    fail "$file is named '$(field name "$file")', .copier-answers.yml '$name'"
done

# The checks run on the forge, from ai-factory's public mirror, at one fixed commit given twice.
checks=.forgejo/workflows/checks.yaml
ref=$(sed -nE "s#^ +uses: https://github\.com/technocomplex-corp/cro-magnon/\.forgejo/workflows/project-checks\.yaml@([0-9a-f]{40})( .*)?\$#\1#p" "$checks" 2>/dev/null | head -n 1)
if [ -z "$ref" ]; then
  fail "$checks does not call project-checks at a fixed commit"
elif ! grep -qsE "^ +factory-ref: $ref( |\$)" "$checks"; then
  fail "$checks does not give the commit it calls as factory-ref"
fi
grep -qsE "^ +uses: technocomplex-corp/cro-magnon/\.github/workflows/project-release\.yaml@[0-9a-f]{40}( |\$)" \
  .github/workflows/release.yaml ||
  fail ".github/workflows/release.yaml does not call project-release at a fixed commit"

[ "$errors" -eq 0 ] || { echo "$errors problem(s): see template/README.md in cro-magnon"; exit 1; }
echo "OK: the project follows the template"
