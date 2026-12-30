#!/usr/bin/env bash
# Checks of the agents' MCP servers (docs/mcp-servers.md#tests), with no cluster: kubernetes-mcp and
# forge-mcp rendered as their Applications render them, their pods held to Pod Security
# `restricted` (their namespaces enforce it), and the scripts linted. test/bootstrap/render.sh
# checks the rest of their rendering (RBAC, NetworkPolicy, configuration); test/mcp/smoke.sh and
# test/forge/accounts.sh run the servers themselves.
#
# Requires: helm, yq (v4), kyverno, shellcheck. Needs network access to the chart repositories.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
fail() {
  echo "FAIL: $*" >&2
  exit 1
}

echo "==> Scripts"
shellcheck -x "$root/test/mcp/check.sh" "$root/test/mcp/smoke.sh"

echo "==> Render"
# shellcheck source=test/mcp/lib.sh
source "$root/test/mcp/lib.sh"
render_app kubernetes-mcp > "$out/kubernetes-mcp.yaml"
render_app forge-mcp > "$out/forge-mcp.yaml"

echo "==> Pod Security restricted"
for name in kubernetes-mcp forge-mcp; do
  [[ "$(yq ".applications.\"$name\".namespaceLabels.\"pod-security.kubernetes.io/enforce\"" "$root/apps/values.yaml")" == "restricted" ]] \
    || fail "the namespace of $name must enforce Pod Security restricted"
  kyverno apply "$root/test/mcp/policies.yaml" --resource "$out/$name.yaml" --remove-color \
    > "$out/kyverno.txt" 2>&1 || { cat "$out/kyverno.txt" >&2; fail "$name's pods break Pod Security restricted"; }
  summary="$(grep -E '^pass: [0-9]+, fail: [0-9]+' "$out/kyverno.txt" | tail -1 || true)"
  echo "    $name: $summary"
  if [[ ! "$summary" =~ fail:\ 0,.*error:\ 0, ]] || [[ "$summary" =~ ^pass:\ 0, ]]; then
    cat "$out/kyverno.txt" >&2
    fail "$name: policy failures or errors"
  fi
done
# The policy does catch a pod that breaks the level.
yq 'select(.kind == "Deployment") |= .spec.template.spec.containers[0].securityContext.allowPrivilegeEscalation = true' \
  "$out/forge-mcp.yaml" > "$out/bad.yaml"
if kyverno apply "$root/test/mcp/policies.yaml" --resource "$out/bad.yaml" --remove-color \
  > "$out/bad.txt" 2>&1 && grep -qE '^pass: [0-9]+, fail: 0,' "$out/bad.txt"; then
  cat "$out/bad.txt" >&2
  fail "a forge-mcp that allows privilege escalation passes the policy"
fi

echo "OK: the MCP servers render and meet Pod Security restricted"
