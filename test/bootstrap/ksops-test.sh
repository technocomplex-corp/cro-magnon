#!/usr/bin/env bash
# Check that the Argo CD repo-server decrypts a SOPS secret with ksops, given an age key.
#
# Requires: kubectl (pointing at the test cluster), sops, age-keygen.
# Run after test/bootstrap/e2e.sh has created the sops-age Secret from AGE_KEY_FILE.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
namespace="${ARGOCD_NAMESPACE:-argocd}"
age_key_file="${AGE_KEY_FILE:?AGE_KEY_FILE must point at the age key given to Argo CD}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

expected="ksops-test-$RANDOM$RANDOM"
recipient="$(age-keygen -y "$age_key_file")"

# Encrypt a throwaway secret with the public key.
cp "$here"/ksops/kustomization.yaml "$here"/ksops/secret-generator.yaml "$work"/
cat > "$work/secret.yaml" <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: ksops-test
stringData:
  value: $expected
YAML
sops --encrypt --age "$recipient" --encrypted-regex '^(data|stringData)$' \
  --input-type yaml --output-type yaml "$work/secret.yaml" > "$work/secret.enc.yaml"
rm "$work/secret.yaml"
if grep -q "$expected" "$work/secret.enc.yaml"; then
  echo "FAIL: the test secret is not encrypted" >&2
  exit 1
fi

# Build it inside the repo-server, with the same flags as Argo CD (argocd-cm). Wait for
# any rollout first (for example after Argo CD adopted its release); `kubectl exec` on the
# Deployment then picks an active pod. Everything runs in one exec, so in one pod.
kubectl -n "$namespace" rollout status deployment/argocd-repo-server --timeout=5m
build_options="$(kubectl -n "$namespace" get configmap argocd-cm \
  -o jsonpath='{.data.kustomize\.buildOptions}')"
tar -C "$work" -cf "$work/ksops-test.tar" kustomization.yaml secret-generator.yaml secret.enc.yaml
# shellcheck disable=SC2016 # expanded inside the pod
output="$(kubectl -n "$namespace" exec -i deployment/argocd-repo-server -c repo-server -- \
  sh -c 'dir=$(mktemp -d) && tar -xf - -C "$dir" && kustomize build $1 "$dir"; rc=$?; rm -rf "$dir"; exit $rc' \
  sh "$build_options" < "$work/ksops-test.tar" || true)"

if printf '%s\n' "$output" | grep -q "value: $expected"; then
  echo "OK: ksops decrypted the test secret in the repo-server"
else
  echo "FAIL: ksops did not decrypt the test secret" >&2
  printf '%s\n' "$output" | sed 's/^/  /' >&2
  exit 1
fi
