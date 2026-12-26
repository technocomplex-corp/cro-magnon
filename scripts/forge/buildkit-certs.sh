#!/usr/bin/env bash
# Generate the mutual TLS material of the BuildKit service (docs/forge.md#buildkit-certificates):
# a CA, the server certificate of BuildKit and the client certificate of the Actions runner.
# The owner runs it once, copies each file into the secret store under the key printed at the
# end, then deletes the directory. Nothing touches the cluster.
#
# Usage: buildkit-certs.sh <output-dir> [buildkit-namespace] [validity-days]
# Requires: openssl.
set -euo pipefail

out="${1:?usage: buildkit-certs.sh <output-dir> [buildkit-namespace] [validity-days]}"
namespace="${2:-buildkit}"
days="${3:-1825}"
service="buildkit"

if [[ -e "$out" ]] && [[ -n "$(ls -A "$out" 2>/dev/null)" ]]; then
  echo "error: $out exists and is not empty; choose a new directory" >&2
  exit 1
fi
mkdir -p "$out"
chmod 700 "$out"
umask 077
cd "$out"

key() { openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$1" 2>/dev/null; }

# CA: signs both certificates, trusted by both sides.
key ca-key.pem
openssl req -x509 -new -key ca-key.pem -sha256 -days "$days" -subj "/CN=forge-buildkit-ca" \
  -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
  -addext "keyUsage=critical,keyCertSign,cRLSign" -out ca.pem

sign() { # <name> <subject> <extensions>
  key "$1-key.pem"
  openssl req -new -key "$1-key.pem" -subj "$2" -out "$1.csr"
  printf '%s\n' "$3" > "$1.ext"
  openssl x509 -req -in "$1.csr" -CA ca.pem -CAkey ca-key.pem -CAcreateserial -sha256 \
    -days "$days" -extfile "$1.ext" -out "$1.pem" 2>/dev/null
  rm -f "$1.csr" "$1.ext"
}

sign server "/CN=$service.$namespace.svc" "basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:$service,DNS:$service.$namespace,DNS:$service.$namespace.svc,DNS:$service.$namespace.svc.cluster.local"

sign client "/CN=forgejo-runner" "basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=clientAuth"

rm -f ca.srl
openssl verify -CAfile ca.pem server.pem client.pem >/dev/null

cat <<MSG
Generated in $out (valid $days days). Copy each file into the secret store (Infisical project
of the platform), under these keys, then delete the directory:

  ca.pem          BUILDKIT_CA_CERT
  server.pem      BUILDKIT_SERVER_CERT
  server-key.pem  BUILDKIT_SERVER_KEY
  client.pem      BUILDKIT_CLIENT_CERT
  client-key.pem  BUILDKIT_CLIENT_KEY

ca-key.pem is needed only to sign new certificates: keep it in the password manager, never in
the cluster.
MSG
