"""
Cloudflare Access JWT verification, stdlib only.

Cloudflare Access puts a signed JWT in the `Cf-Access-Jwt-Assertion` header of
every request it lets through. Checking that token here is what ties the console
to the Access policy: a request that reaches the port any other way (straight
from the LAN, from WireGuard, from another container) carries no valid token and
is refused.

Reference: https://developers.cloudflare.com/cloudflare-one/identity/authorization-cookie/validating-json/

Checks: RS256 signature against the team's published keys, `iss` equals the team
domain, `aud` contains the application's AUD tag, and `exp` / `nbf` / `iat`.

Availability: with no key set ever fetched, every request is refused (fail closed).
Once keys are held, a failed refresh does not lock the operator out: the last good
set stays in use for a grace period (CF_ACCESS_KEY_GRACE seconds, default 1 h).
Refreshes of a held set happen outside the lock, so a slow endpoint delays one
request, not all of them. Cloudflare keeps a rotated-out key valid for days, so
an hour-old set is still a correct set.
"""
from __future__ import annotations

import base64
import hashlib
import hmac
import json
import os
import sys
import threading
import time
import urllib.request

HEADER = "Cf-Access-Jwt-Assertion"
LEEWAY = 60                 # seconds of clock skew tolerated
JWKS_TTL = 600              # refetch the signing keys at most this often...
JWKS_MISS_COOLDOWN = 30     # ...or this often when a token names an unknown key / after a failure
JWKS_GRACE = int(os.environ.get("CF_ACCESS_KEY_GRACE", "3600"))  # keep a stale set this long
FETCH_TIMEOUT = 3
MAX_JWKS_BYTES = 256 * 1024

# DER prefix of DigestInfo(SHA-256), as used by RSASSA-PKCS1-v1_5 (RFC 8017 §9.2).
_SHA256_DIGESTINFO = bytes.fromhex("3031300d060960864801650304020105000420")


INVALID_TOKEN = "invalid_token"        # the caller is not authenticated: 401
KEYS_UNAVAILABLE = "keys_unavailable"  # the console cannot verify anything: 503
NOT_CONFIGURED = "not_configured"      # CF_ACCESS_TEAM_DOMAIN / CF_ACCESS_AUD missing: 503


class AccessDenied(Exception):
    """The request was not let through. `reason` says whose fault it is:
    INVALID_TOKEN (the caller's), KEYS_UNAVAILABLE or NOT_CONFIGURED (the console's)."""

    def __init__(self, message: str, reason: str = INVALID_TOKEN):
        super().__init__(message)
        self.reason = reason


def _b64url(data: str) -> bytes:
    return base64.urlsafe_b64decode(data + "=" * (-len(data) % 4))


def _int(data: str) -> int:
    return int.from_bytes(_b64url(data), "big")


def rs256_verify(signing_input: bytes, signature: bytes, n: int, e: int) -> bool:
    """RSASSA-PKCS1-v1_5 verification with SHA-256."""
    k = (n.bit_length() + 7) // 8
    if len(signature) != k:
        return False
    s = int.from_bytes(signature, "big")
    if s >= n:
        return False
    em = pow(s, e, n).to_bytes(k, "big")
    t = _SHA256_DIGESTINFO + hashlib.sha256(signing_input).digest()
    if k < len(t) + 11:
        return False
    expected = b"\x00\x01" + b"\xff" * (k - len(t) - 3) + b"\x00" + t
    return hmac.compare_digest(em, expected)


class Verifier:
    def __init__(self, team_domain: str, audience: str, fetch=None):
        team_domain = (team_domain or "").strip().rstrip("/")
        if team_domain and "://" not in team_domain:
            team_domain = "https://" + team_domain
        self.issuer = team_domain
        self.audience = (audience or "").strip()
        self.certs_url = f"{team_domain}/cdn-cgi/access/certs"
        self._fetch = fetch or self._http_fetch
        self._keys: dict[str, tuple[int, int]] = {}
        self._fetched_at = 0.0          # last successful fetch
        self._attempted_at = 0.0        # last attempt, successful or not
        self._refreshing = False
        self._lock = threading.Lock()

    @property
    def configured(self) -> bool:
        return bool(self.issuer and self.audience)

    @staticmethod
    def _http_fetch(url: str) -> dict:
        with urllib.request.urlopen(url, timeout=FETCH_TIMEOUT) as resp:  # noqa: S310 — fixed URL
            body = resp.read(MAX_JWKS_BYTES + 1)
        if len(body) > MAX_JWKS_BYTES:
            raise ValueError("signing-key document too large")
        return json.loads(body)

    def _download(self) -> dict[str, tuple[int, int]]:
        doc = self._fetch(self.certs_url)
        keys = {}
        for jwk in doc.get("keys", []) if isinstance(doc, dict) else []:
            if jwk.get("kty") == "RSA" and jwk.get("kid") and jwk.get("n") and jwk.get("e"):
                keys[jwk["kid"]] = (_int(jwk["n"]), _int(jwk["e"]))
        if not keys:
            raise ValueError("Access published no usable signing key")
        return keys

    def _refresh(self) -> None:
        """Fetch the key set and record the outcome. Never raises."""
        try:
            keys, error = self._download(), None
        except Exception as exc:  # noqa: BLE001
            keys, error = None, exc
        with self._lock:
            self._attempted_at = time.time()
            self._refreshing = False
            if keys:
                self._keys, self._fetched_at = keys, self._attempted_at
            elif self._keys and self._attempted_at - self._fetched_at > JWKS_GRACE:
                self._keys = {}     # stale beyond the grace period: stop trusting it
        if error is not None:
            held = "keeping the previous keys" if self._keys else "no usable keys held"
            print(f"[cfaccess] cannot fetch Access signing keys ({held}): {error}",
                  file=sys.stderr, flush=True)

    def _key(self, kid: str) -> tuple[int, int]:
        now = time.time()
        with self._lock:
            have = bool(self._keys)
            due = (now - self._fetched_at > JWKS_TTL or kid not in self._keys) \
                and now - self._attempted_at > JWKS_MISS_COOLDOWN
            claim = due and not self._refreshing
            if claim:
                self._refreshing = True
        if claim and have and kid in self._keys:
            # Routine expiry of a held set: refresh in the background, answer now.
            threading.Thread(target=self._refresh, daemon=True).start()
        elif claim:
            # No keys yet, or a key we have never seen (Access rotated): only this
            # request waits for the fetch; the lock is not held meanwhile.
            self._refresh()
        with self._lock:
            if not self._keys:
                raise AccessDenied("Access signing keys unavailable", KEYS_UNAVAILABLE)
            if kid not in self._keys:
                if self._attempted_at > self._fetched_at:
                    # The last refresh failed: the key may well exist (rotation), we
                    # just could not fetch it. The console's fault, not the caller's.
                    raise AccessDenied("token signed by a key not held, and the signing keys "
                                       "cannot be refreshed", KEYS_UNAVAILABLE)
                raise AccessDenied("token signed by an unknown key")
            return self._keys[kid]

    def verify(self, token: str | None) -> dict:
        """Return the token's claims, or raise AccessDenied."""
        if not self.configured:
            raise AccessDenied("console not configured (CF_ACCESS_TEAM_DOMAIN / CF_ACCESS_AUD)",
                               NOT_CONFIGURED)
        if not token:
            raise AccessDenied("no Cloudflare Access token on the request")
        try:
            head_b64, body_b64, sig_b64 = token.split(".")
            header = json.loads(_b64url(head_b64))
            claims = json.loads(_b64url(body_b64))
            signature = _b64url(sig_b64)
        except Exception as exc:  # noqa: BLE001
            raise AccessDenied("malformed token") from exc
        # Valid JSON that is not an object (a list, a number) is malformed too.
        if not isinstance(header, dict) or not isinstance(claims, dict):
            raise AccessDenied("malformed token")
        if header.get("alg") != "RS256":
            raise AccessDenied("unexpected token algorithm")
        n, e = self._key(str(header.get("kid", "")))
        if not rs256_verify(f"{head_b64}.{body_b64}".encode(), signature, n, e):
            raise AccessDenied("bad token signature")

        now = time.time()
        if claims.get("iss") != self.issuer:
            raise AccessDenied("token issued by another team")
        aud = claims.get("aud")
        if self.audience not in (aud if isinstance(aud, list) else [aud]):
            raise AccessDenied("token issued for another application")
        if not isinstance(claims.get("exp"), (int, float)) or claims["exp"] < now - LEEWAY:
            raise AccessDenied("token expired")
        for claim in ("nbf", "iat"):
            if isinstance(claims.get(claim), (int, float)) and claims[claim] > now + LEEWAY:
                raise AccessDenied("token not valid yet")
        return claims
