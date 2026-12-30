"""Copies the cluster's ServiceAccount signing keys (JWKS) into a file that agentgateway reads.

agentgateway fetches a remote JWKS without a client credential nor a private CA, and the API
server's keys need both: this fetcher reads them with the pod's own ServiceAccount token (bound by
the default `system:service-account-issuer-discovery` ClusterRoleBinding) and the cluster's CA, then
replaces the file atomically; agentgateway watches it and reloads the keys.

  fetch_jwks.py once ISSUER OUT    check the issuer, write the keys (the init container)
  fetch_jwks.py loop ISSUER OUT    then again every JWKS_REFRESH_SECONDS (the sidecar)
"""

import json
import os
import ssl
import sys
import time
import urllib.request

# The API server; another one only in the test (test/agent-gateway/gateway.sh).
API = os.environ.get("JWKS_API_URL", "https://kubernetes.default.svc")
TOKEN = os.environ.get("JWKS_TOKEN_FILE", "/var/run/secrets/tokens/api/token")
CA = os.environ.get("JWKS_CA_FILE", "/var/run/secrets/tokens/api/ca.crt")


def get(path):
    with open(TOKEN, encoding="utf-8") as f:
        token = f.read().strip()
    request = urllib.request.Request(API + path, headers={"Authorization": f"Bearer {token}", "Accept": "application/json"})
    context = ssl.create_default_context(cafile=CA)
    with urllib.request.urlopen(request, timeout=20, context=context) as response:
        return json.loads(response.read())


def fetch(issuer, out):
    discovered = get("/.well-known/openid-configuration").get("issuer")
    if discovered != issuer:
        raise SystemExit(
            f"error: the cluster's service account issuer is {discovered!r}, the gateway expects {issuer!r}: "
            "set auth.issuer (docs/agent-gateway.md#turn-it-on-in-an-instance)"
        )
    jwks = get("/openid/v1/jwks")
    keys = jwks.get("keys") if isinstance(jwks, dict) else None
    if not keys or not all(isinstance(key, dict) and key.get("kty") for key in keys):
        raise ValueError("the cluster's JWKS has no key")
    data = json.dumps(jwks, sort_keys=True)
    try:
        with open(out, encoding="utf-8") as f:
            if f.read() == data:
                return False
    except FileNotFoundError:
        pass
    tmp = f"{out}.tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(data)
    os.replace(tmp, out)
    return True


def log(message):
    print(json.dumps({"time": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "scope": "jwks-fetcher", "message": message}), flush=True)


def main():
    if len(sys.argv) != 4 or sys.argv[1] not in ("once", "loop"):
        sys.exit(__doc__)
    mode, issuer, out = sys.argv[1:]
    if mode == "once":
        fetch(issuer, out)
        log(f"wrote the cluster's signing keys to {out}")
        return
    interval = int(os.environ.get("JWKS_REFRESH_SECONDS", "300"))
    while True:
        time.sleep(interval)
        try:
            if fetch(issuer, out):
                log(f"the cluster's signing keys changed: wrote them to {out}")
        except SystemExit as error:
            # The issuer changed under a running gateway: keep the last keys, say so at each round.
            log(str(error))
        except Exception as error:  # noqa: BLE001 - keep the last keys, try again at the next round
            log(f"error: could not read the cluster's signing keys, keeping the last ones: {error}")


if __name__ == "__main__":
    main()
