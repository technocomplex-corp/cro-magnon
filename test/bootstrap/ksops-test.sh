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

# Build it inside the repo-server, with the same flags as Argo CD (argocd-cm).
pod="$(kubectl -n "$namespace" get pods -l app.kubernetes.io/component=repo-server \
  -o jsonpath='{.items[0].metadata.name}')"
build_options="$(kubectl -n "$namespace" get configmap argocd-cm \
  -o jsonpath='{.data.kustomize\.buildOptions}')"
kubectl -n "$namespace" exec "$pod" -c repo-server -- rm -rf /tmp/ksops-test
kubectl -n "$namespace" exec "$pod" -c repo-server -- mkdir -p /tmp/ksops-test
for f in kustomization.yaml secret-generator.yaml secret.enc.yaml; do
  kubectl -n "$namespace" exec -i "$pod" -c repo-server -- \
    sh -c "cat > /tmp/ksops-test/$f" < "$work/$f"
done
# shellcheck disable=SC2086 # build options are a list of flags
output="$(kubectl -n "$namespace" exec "$pod" -c repo-server -- \
  kustomize build $build_options /tmp/ksops-test)"
kubectl -n "$namespace" exec "$pod" -c repo-server -- rm -rf /tmp/ksops-test

if printf '%s\n' "$output" | grep -q "value: $expected"; then
  echo "OK: ksops decrypted the test secret in the repo-server"
else
  echo "FAIL: ksops did not decrypt the test secret" >&2
  printf '%s\n' "$output" | sed 's/^/  /' >&2
  exit 1
fi
