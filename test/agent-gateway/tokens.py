#!/usr/bin/env python3
"""Test keys and tokens shaped like Kubernetes ServiceAccount tokens (docs/agent-gateway.md#tests).

Signs with the openssl command (RS256), so that the test needs Python's standard library only.

Usage:
  tokens.py jwks KEY.pem OUT.json        the JWKS of an RSA key (as the cluster's /openid/v1/jwks)
  tokens.py token KEY.pem ISSUER AUDIENCE NAMESPACE NAME [EXPIRES_IN]
                                         a token of ServiceAccount NAMESPACE/NAME, on stdout
"""

import base64
import json
import subprocess
import sys
import time


def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def key_id(key):
    return "test-" + key.rsplit("/", 1)[-1].removesuffix(".pem")


def jwks(key, out):
    modulus = subprocess.run(
        ["openssl", "rsa", "-in", key, "-noout", "-modulus"], check=True, capture_output=True, text=True
    ).stdout.strip().split("=", 1)[1]
    n = bytes.fromhex(modulus)
    document = {
        "keys": [
            {
                "kty": "RSA",
                "use": "sig",
                "alg": "RS256",
                "kid": key_id(key),
                "n": b64url(n),
                "e": b64url((65537).to_bytes(3, "big")),
            }
        ]
    }
    with open(out, "w", encoding="utf-8") as f:
        json.dump(document, f)


def token(key, issuer, audience, namespace, name, expires_in=600):
    now = int(time.time())
    header = {"alg": "RS256", "kid": key_id(key), "typ": "JWT"}
    claims = {
        "iss": issuer,
        "aud": [audience],
        "sub": f"system:serviceaccount:{namespace}:{name}",
        "iat": now,
        "nbf": now,
        "exp": now + int(expires_in),
        "kubernetes.io": {"namespace": namespace, "serviceaccount": {"name": name, "uid": "00000000-0000-0000-0000-000000000000"}},
    }
    signing_input = f"{b64url(json.dumps(header).encode())}.{b64url(json.dumps(claims).encode())}"
    signature = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", key], input=signing_input.encode(), check=True, capture_output=True
    ).stdout
    return f"{signing_input}.{b64url(signature)}"


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "jwks":
        jwks(sys.argv[2], sys.argv[3])
    elif len(sys.argv) in (7, 8) and sys.argv[1] == "token":
        print(token(*sys.argv[2:]))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
