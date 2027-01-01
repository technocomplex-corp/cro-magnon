"""Console tests. Stdlib only: python3 -m unittest discover -s console/tests

The QR fixture (qr-mobile.json) is real `orca-ide pair --mobile --json` output from
a throwaway server advertising a documentation-only address (192.0.2.10).
"""
from __future__ import annotations

import base64
import hashlib
import http.client
import json
import os
import random
import stat
import sys
import tempfile
import threading
import time
import unittest
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

import cfaccess  # noqa: E402

TEAM = "https://example-team.cloudflareaccess.com"
AUD = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


# --- a real RSA key, generated without third-party code -------------------------

def _is_prime(n: int, rounds: int = 32) -> bool:
    if n < 4:
        return n in (2, 3)
    for p in (2, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37):
        if n % p == 0:
            return n == p
    d, r = n - 1, 0
    while d % 2 == 0:
        d //= 2
        r += 1
    for _ in range(rounds):
        x = pow(random.randrange(2, n - 2), d, n)
        if x in (1, n - 1):
            continue
        for _ in range(r - 1):
            x = pow(x, 2, n)
            if x == n - 1:
                break
        else:
            return False
    return True


def _prime(bits: int) -> int:
    while True:
        c = random.getrandbits(bits) | (1 << (bits - 1)) | 1
        if _is_prime(c):
            return c


def make_key(bits: int = 2048):
    e = 65537
    while True:
        p, q = _prime(bits // 2), _prime(bits // 2)
        phi = (p - 1) * (q - 1)
        if p != q and phi % e:
            n = p * q
            if n.bit_length() == bits:
                return n, e, pow(e, -1, phi)


def b64u(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def sign(key, claims: dict, kid: str = "k1", alg: str = "RS256") -> str:
    n, _, d = key
    head = b64u(json.dumps({"alg": alg, "kid": kid, "typ": "JWT"}).encode())
    body = b64u(json.dumps(claims).encode())
    k = (n.bit_length() + 7) // 8
    t = cfaccess._SHA256_DIGESTINFO + hashlib.sha256(f"{head}.{body}".encode()).digest()
    em = b"\x00\x01" + b"\xff" * (k - len(t) - 3) + b"\x00" + t
    sig = pow(int.from_bytes(em, "big"), d, n).to_bytes(k, "big")
    return f"{head}.{body}.{b64u(sig)}"


KEY = make_key()
OTHER_KEY = make_key()


def jwks(*pairs):
    return {"keys": [{"kty": "RSA", "alg": "RS256", "kid": kid,
                      "n": b64u(k[0].to_bytes((k[0].bit_length() + 7) // 8, "big")),
                      "e": b64u(k[1].to_bytes(3, "big"))} for kid, k in pairs]}


def claims(**over):
    now = int(time.time())
    c = {"iss": TEAM, "aud": [AUD], "exp": now + 600, "iat": now, "nbf": now,
         "email": "op@example.com", "sub": "user-1"}
    c.update(over)
    return c


def verifier(*pairs):
    calls = []

    def fetch(url):
        calls.append(url)
        return jwks(*(pairs or (("k1", KEY),)))
    v = cfaccess.Verifier(TEAM, AUD, fetch=fetch)
    v.calls = calls
    return v


class VerifierTests(unittest.TestCase):
    def test_valid_token(self):
        v = verifier()
        self.assertEqual(v.verify(sign(KEY, claims()))["email"], "op@example.com")
        self.assertEqual(v.calls, [f"{TEAM}/cdn-cgi/access/certs"])

    def test_team_domain_without_scheme(self):
        v = cfaccess.Verifier("example-team.cloudflareaccess.com/", AUD, fetch=lambda u: jwks(("k1", KEY)))
        self.assertEqual(v.verify(sign(KEY, claims()))["sub"], "user-1")

    def test_refusals(self):
        v = verifier()
        good = sign(KEY, claims())
        head, body, sig = good.split(".")
        cases = {
            "missing": None,
            "garbage": "not-a-jwt",
            "forged signature": sign(OTHER_KEY, claims()),
            "tampered body": f"{head}.{b64u(json.dumps(claims(email='evil@x')).encode())}.{sig}",
            "alg none": sign(KEY, claims(), alg="none"),
            "other team": sign(KEY, claims(iss="https://evil.cloudflareaccess.com")),
            "other app": sign(KEY, claims(aud=["nope"])),
            "expired": sign(KEY, claims(exp=int(time.time()) - 3600)),
            "no exp": sign(KEY, {k: v for k, v in claims().items() if k != "exp"}),
            "future": sign(KEY, claims(nbf=int(time.time()) + 3600)),
            "unknown kid": sign(KEY, claims(), kid="k2"),
        }
        for name, token in cases.items():
            with self.subTest(name), self.assertRaises(cfaccess.AccessDenied) as cm:
                v.verify(token)
            self.assertEqual(cm.exception.reason, cfaccess.INVALID_TOKEN, name)

    def test_string_audience(self):
        self.assertTrue(verifier().verify(sign(KEY, claims(aud=AUD))))

    def test_key_rotation_refetches(self):
        keys = [("k1", KEY)]
        v = cfaccess.Verifier(TEAM, AUD, fetch=lambda u: jwks(*keys))
        v.verify(sign(KEY, claims()))
        keys.append(("k2", OTHER_KEY))
        v._fetched_at -= cfaccess.JWKS_MISS_COOLDOWN + 1
        v._attempted_at -= cfaccess.JWKS_MISS_COOLDOWN + 1
        self.assertTrue(v.verify(sign(OTHER_KEY, claims(), kid="k2")))

    def test_unknown_kid_refetch_is_rate_limited(self):
        v = verifier()
        v.verify(sign(KEY, claims()))
        for _ in range(5):
            with self.assertRaises(cfaccess.AccessDenied):
                v.verify(sign(OTHER_KEY, claims(), kid="bogus"))
        self.assertEqual(len(v.calls), 1)

    def test_outage_keeps_held_keys_within_grace(self):
        state = {"up": True}

        def fetch(url):
            if not state["up"]:
                raise OSError("network unreachable")
            return jwks(("k1", KEY))
        v = cfaccess.Verifier(TEAM, AUD, fetch=fetch)
        token = sign(KEY, claims())
        v.verify(token)
        state["up"] = False
        # Keys are past their TTL and the endpoint is down: still accepted (grace).
        v._fetched_at = v._attempted_at = time.time() - cfaccess.JWKS_TTL - 60
        self.assertTrue(v.verify(token))
        v._refresh()                                    # the background refresh, run inline
        self.assertTrue(v.verify(token))
        # Beyond the grace period the stale set is dropped: fail closed.
        v._fetched_at = time.time() - cfaccess.JWKS_GRACE - 60
        v._attempted_at = 0
        with self.assertRaises(cfaccess.AccessDenied) as cm:
            v.verify(token)
        self.assertEqual(cm.exception.reason, cfaccess.KEYS_UNAVAILABLE)
        # Endpoint back: recovers on its own.
        state["up"] = True
        v._attempted_at = 0
        self.assertTrue(v.verify(token))

    def test_never_fetched_fails_closed(self):
        def down(url):
            raise OSError("network unreachable")
        with self.assertRaises(cfaccess.AccessDenied) as cm:
            cfaccess.Verifier(TEAM, AUD, fetch=down).verify(sign(KEY, claims()))
        self.assertEqual(cm.exception.reason, cfaccess.KEYS_UNAVAILABLE)

    def test_unknown_kid_during_outage_is_the_consoles_fault(self):
        state = {"up": True}

        def fetch(url):
            if not state["up"]:
                raise OSError("network unreachable")
            return jwks(("k1", KEY))
        v = cfaccess.Verifier(TEAM, AUD, fetch=fetch)
        v.verify(sign(KEY, claims()))
        rotated = sign(OTHER_KEY, claims(), kid="k2")
        # Keys fresh, last fetch fine: an unknown kid is the token's problem.
        with self.assertRaises(cfaccess.AccessDenied) as cm:
            v.verify(rotated)
        self.assertEqual(cm.exception.reason, cfaccess.INVALID_TOKEN)
        # Access rotated while the endpoint is down: we cannot tell, so we say so.
        state["up"] = False
        v._attempted_at -= cfaccess.JWKS_MISS_COOLDOWN + 1
        with self.assertRaises(cfaccess.AccessDenied) as cm:
            v.verify(rotated)
        self.assertEqual(cm.exception.reason, cfaccess.KEYS_UNAVAILABLE)
        self.assertTrue(v.verify(sign(KEY, claims())))   # held keys still serve

    def test_slow_refresh_does_not_block_others(self):
        gate = threading.Event()
        calls = []

        def fetch(url):
            calls.append(url)
            if len(calls) > 1:
                gate.wait(5)                            # the refresh hangs
            return jwks(("k1", KEY))
        v = cfaccess.Verifier(TEAM, AUD, fetch=fetch)
        token = sign(KEY, claims())
        v.verify(token)
        v._fetched_at = v._attempted_at = time.time() - cfaccess.JWKS_TTL - 60
        start = time.time()
        for _ in range(3):
            v.verify(token)                             # answered from the held keys
        self.assertLess(time.time() - start, 1)
        gate.set()

    def test_oversized_key_document_is_refused(self):
        import io
        from unittest import mock
        big = io.BytesIO(b"{" + b" " * (cfaccess.MAX_JWKS_BYTES + 10) + b"}")
        with mock.patch("urllib.request.urlopen", return_value=mock.MagicMock(
                __enter__=lambda s: big, __exit__=lambda *a: False)):
            with self.assertRaises(ValueError):
                cfaccess.Verifier._http_fetch("https://x/certs")

    def test_unconfigured_fails_closed(self):
        for team, aud in (("", AUD), (TEAM, ""), ("", "")):
            with self.assertRaises(cfaccess.AccessDenied) as cm:
                cfaccess.Verifier(team, aud, fetch=lambda u: jwks(("k1", KEY))).verify(sign(KEY, claims()))
            self.assertEqual(cm.exception.reason, cfaccess.NOT_CONFIGURED)


# --- the HTTP layer, against fake orca-ide / gh binaries --------------------------

FAKE_ORCA = r'''#!/usr/bin/env python3
import json, os, sys
args = [a for a in sys.argv[1:] if a != "--json"]
log = os.environ["FAKE_LOG"]
open(log, "a").write(json.dumps(args) + "\n")
if args == ["--version"]:
    print("1.4.291"); sys.exit(0)
if args[:2] == ["pair", "devices"]:
    print(json.dumps({"ok": True, "result": {"devices": [
        {"deviceId": "9a02b793-b642-4251-8a8f-4e51d5f288ee", "name": "<img src=x onerror=alert(1)>",
         "scope": "runtime", "pairedAt": 1, "lastSeenAt": None}]}})); sys.exit(0)
if args[:2] == ["pair", "revoke"]:
    print(json.dumps({"ok": False, "error": {"code": "device_not_found", "message": "No device"}})); sys.exit(1)
if args[:1] == ["pair"]:
    addr = args[args.index("--address") + 1]
    res = {"available": True, "scope": "mobile" if "--mobile" in args else "runtime",
           "pairingUrl": "orca://pair?code=abc", "endpoint": addr, "webClientUrl": None,
           "qr": json.load(open(os.environ["FAKE_QR"])) if "--mobile" in args else None}
    print(json.dumps({"ok": True, "result": res})); sys.exit(0)
sys.exit(2)
'''

FAKE_GH = r'''#!/bin/sh
if [ "$1 $2" = "auth status" ]; then echo '{"hosts":{}}'; exit 1; fi
exit 0
'''


class HttpTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        tmp = Path(cls.tmp.name)
        for name, body in (("orca-ide", FAKE_ORCA), ("gh", FAKE_GH),
                           ("orca-agent-path", f"#!/bin/sh\necho {tmp}\n")):
            p = tmp / name
            p.write_text(body)
            p.chmod(p.stat().st_mode | stat.S_IEXEC)
        cls.log = tmp / "calls.log"
        os.environ.update(FAKE_LOG=str(cls.log), FAKE_QR=str(HERE / "qr-mobile.json"),
                          PATH=f"{tmp}:{os.environ['PATH']}", HOME=str(tmp),
                          ORCA_IDE=str(tmp / "orca-ide"), ORCA_PAIRING_ADDRESS="192.0.2.10",
                          ORCA_PUBLIC_ADDRESS="https://orca.example.com")
        import app
        cls.app = app
        app.ORCA_IDE = str(tmp / "orca-ide")
        app.PAIRING_ADDRESS, app.PUBLIC_ADDRESS = "192.0.2.10", "https://orca.example.com"
        app.HOME = tmp
        cls.git_held = app.gitaccounts.HOME, app.gitaccounts.GIT_DIR
        app.gitaccounts.HOME, app.gitaccounts.GIT_DIR = tmp, tmp / ".config" / "orca-git"
        # No real `claude` from the host: the agents' PATH is the fakes' directory.
        app.CLAUDE_PINNED = tmp / "no-claude"
        app.AGENT_PATH_SCRIPT = str(tmp / "orca-agent-path")
        app.VERIFIER = verifier()
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), app.Handler)
        cls.port = cls.server.server_address[1]
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.app.gitaccounts.HOME, cls.app.gitaccounts.GIT_DIR = cls.git_held
        cls.server.shutdown()
        cls.tmp.cleanup()

    def req(self, method, path, body=None, token=True, headers=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        h = {"Host": "console.example.com"}
        if token:
            h[cfaccess.HEADER] = sign(KEY, claims())
        if body is not None:
            h.update({"Content-Type": "application/json", "Origin": "https://console.example.com"})
        h.update(headers or {})
        conn.request(method, path, body=json.dumps(body) if body is not None else None, headers=h)
        r = conn.getresponse()
        data = r.read()
        conn.close()
        return r.status, r.headers, data

    def test_healthz_is_open(self):
        self.assertEqual(self.req("GET", "/healthz", token=False)[0], 200)

    def test_everything_else_requires_access(self):
        for method, path, body in (("GET", "/", None), ("GET", "/app.js", None), ("GET", "/git.js", None),
                                   ("GET", "/api/state", None), ("POST", "/api/pair", {"target": "desktop"}),
                                   ("POST", "/api/git/token", {"forge": "gitea", "token": "x"})):
            with self.subTest(path):
                self.assertEqual(self.req(method, path, body, token=False)[0], 401)
        forged = sign(OTHER_KEY, claims())
        self.assertEqual(self.req("GET", "/", headers={cfaccess.HEADER: forged}, token=False)[0], 401)

    def test_key_outage_is_503_not_401(self):
        def down(url):
            raise OSError("network unreachable")
        held, self.app.VERIFIER = self.app.VERIFIER, cfaccess.Verifier(TEAM, AUD, fetch=down)
        try:
            status, _, data = self.req("GET", "/api/state")
            self.assertEqual(status, 503)
            body = json.loads(data)
            self.assertEqual(body["reason"], cfaccess.KEYS_UNAVAILABLE)
            self.assertNotIn("Cloudflare Access.", body["error"])
            status, _, data = self.req("GET", "/")
            self.assertEqual(status, 503)
            self.assertIn("cannot check your session", data.decode())
            # A caller with no token is still refused as such, not blamed on the keys.
            status, _, data = self.req("GET", "/api/state", token=False)
            self.assertEqual((status, json.loads(data)["reason"]), (401, cfaccess.INVALID_TOKEN))
        finally:
            self.app.VERIFIER = held

    def test_unconfigured_is_503(self):
        held, self.app.VERIFIER = self.app.VERIFIER, cfaccess.Verifier("", "")
        try:
            status, _, data = self.req("GET", "/api/state")
            self.assertEqual((status, json.loads(data)["reason"]), (503, cfaccess.NOT_CONFIGURED))
        finally:
            self.app.VERIFIER = held

    def test_page_and_headers(self):
        status, headers, data = self.req("GET", "/")
        self.assertEqual(status, 200)
        self.assertIn(b"Orca", data)
        self.assertIn("script-src 'self'", headers["Content-Security-Policy"])
        self.assertEqual(headers["Cache-Control"], "no-store")

    def test_state(self):
        status, _, data = self.req("GET", "/api/state")
        s = json.loads(data)
        self.assertEqual(s["user"], "op@example.com")
        self.assertEqual(s["orcaVersion"], "1.4.291")
        self.assertEqual(s["devices"]["devices"][0]["name"], "<img src=x onerror=alert(1)>")
        self.assertEqual((s["git"]["accounts"], s["git"]["rules"]), ([], []))
        self.assertEqual({c["name"] for c in s["git"]["clis"]}, {"gh", "glab", "tea"})
        self.assertFalse(s["ssh"]["present"])
        self.assertEqual((s["claude"]["installed"], s["claude"]["override"]), (False, False))

    def test_csrf(self):
        ok = {"Origin": "https://console.example.com"}
        self.assertEqual(self.req("POST", "/api/pair", {"target": "desktop"},
                                  headers={"Origin": "https://evil.example"})[0], 403)
        self.assertEqual(self.req("POST", "/api/pair", {"target": "desktop"},
                                  headers={"Content-Type": "text/plain", **ok})[0], 415)

    def test_pair_targets(self):
        for target, addr in (("desktop", "192.0.2.10"), ("browser", "https://orca.example.com")):
            with self.subTest(target):
                d = json.loads(self.req("POST", "/api/pair", {"target": target})[2])
                self.assertTrue(d["ok"])
                self.assertEqual(d["link"]["endpoint"], addr)
        d = json.loads(self.req("POST", "/api/pair", {"target": "browser"})[2])
        self.assertEqual(d["link"]["openUrl"], "https://orca.example.com/")
        d = json.loads(self.req("POST", "/api/pair", {"target": "mobile", "rotate": True})[2])
        self.assertTrue(d["link"]["qrSvg"].startswith("<svg"))
        last = json.loads(self.log.read_text().splitlines()[-1])
        self.assertEqual(last, ["pair", "--address", "192.0.2.10", "--mobile", "--rotate"])
        d = json.loads(self.req("POST", "/api/pair", {"target": "nope"})[2])
        self.assertFalse(d["ok"])

    def test_pair_address_passed_as_is(self):
        # The chart adds the pairing Service's port; the console adds nothing.
        for address in ("192.0.2.10:30768", "[2001:db8::10]:30768", "ws://192.0.2.10:30768"):
            with self.subTest(address), mock.patch.object(self.app, "PAIRING_ADDRESS", address):
                for target in ("desktop", "mobile"):
                    d = json.loads(self.req("POST", "/api/pair", {"target": target})[2])
                    self.assertTrue(d["ok"])
                    last = json.loads(self.log.read_text().splitlines()[-1])
                    self.assertEqual(last[:3], ["pair", "--address", address])

    def test_revoke(self):
        d = json.loads(self.req("POST", "/api/devices/revoke", {"deviceId": "--rotate"})[2])
        self.assertFalse(d["ok"])
        d = json.loads(self.req("POST", "/api/devices/revoke",
                                {"deviceId": "9a02b793-b642-4251-8a8f-4e51d5f288ee"})[2])
        self.assertEqual(d, {"ok": False, "error": "No device"})
        last = json.loads(self.log.read_text().splitlines()[-1])
        self.assertEqual(last, ["pair", "revoke", "--device-id", "9a02b793-b642-4251-8a8f-4e51d5f288ee"])

    def test_agents(self):
        import agents
        held = agents.HOME, agents.FETCH
        agents.HOME = Path(self.tmp.name)

        def offline(url, limit=0):
            raise OSError("offline")
        agents.FETCH = offline
        agents._LATEST.clear()
        try:
            d = json.loads(self.req("GET", "/api/agents")[2])
            self.assertEqual([a["id"] for a in d["agents"]], ["claude", "codex", "opencode", "gemini", "vibe"])
            self.assertEqual({a["installed"] for a in d["agents"]}, {False})
            self.assertEqual(d["agents"][0]["latestError"], "offline")
            d = json.loads(self.req("POST", "/api/agents/run",
                                    {"agent": "codex", "action": "install", "version": "latest"})[2])
            self.assertFalse(d["ok"])
            d = json.loads(self.req("POST", "/api/agents/run", {"agent": "nope", "action": "install"})[2])
            self.assertEqual(d, {"ok": False, "error": "Unknown agent."})
            self.assertEqual(json.loads(self.req("GET", "/api/agents/job")[2])["status"], "idle")
            self.assertEqual(self.req("POST", "/api/agents/run", {"agent": "codex", "action": "remove"},
                                      headers={"Origin": "https://evil.example"})[0], 403)
        finally:
            agents.HOME, agents.FETCH = held

    def test_git_actions(self):
        d = json.loads(self.req("POST", "/api/git/rule", {"prefix": "http://x", "account": "a"})[2])
        self.assertEqual(d, {"ok": False, "error": d["error"]})
        self.assertIn("https://", d["error"])
        d = json.loads(self.req("POST", "/api/git/cli/install", {"name": "nope"})[2])
        self.assertEqual(d, {"ok": False, "error": "Unknown CLI."})
        self.assertEqual(json.loads(self.req("GET", "/api/git/login")[2]), {"ok": True, "status": "idle"})

    def test_bad_bodies(self):
        self.assertEqual(self.req("POST", "/api/pair", ["x"])[0], 400)
        self.assertEqual(self.req("POST", "/api/pair", {"target": "desktop"},
                                  headers={"Content-Length": "abc"})[0], 413)


FAKE_CLAUDE = """#!/bin/sh
echo run >> "$(dirname "$0")/calls"
[ "$1" = "--version" ] && echo "%s (Claude Code)"
"""
AGENT_PATH = HERE.parent.parent / "docker" / "orca-agent-path"


class ClaudeTests(unittest.TestCase):
    """Which `claude` the agents resolve first: the image's pinned binary, or an
    override under $HOME. Goes through the real docker/orca-agent-path, so the
    console and the entrypoint are tested against the same PATH."""

    def setUp(self):
        import app
        self.app = app
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name) / "home"
        image_bin = Path(self.tmp.name) / "usr-local-bin"
        image_bin.mkdir(parents=True)
        self.home.mkdir()
        self.pinned = self.fake(image_bin, "2.1.332")
        self.held = ({k: os.environ.get(k) for k in ("PATH", "HOME")},
                     app.CLAUDE_PINNED, app.AGENT_PATH_SCRIPT)
        os.environ.update(PATH=f"{image_bin}:/usr/bin:/bin", HOME=str(self.home))
        app.CLAUDE_PINNED, app.AGENT_PATH_SCRIPT = self.pinned, str(AGENT_PATH)
        app._CLAUDE_VERSIONS.clear()

    def tearDown(self):
        env, self.app.CLAUDE_PINNED, self.app.AGENT_PATH_SCRIPT = self.held
        for k, v in env.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        self.tmp.cleanup()

    def fake(self, where: Path, version: str, body: str = FAKE_CLAUDE) -> Path:
        where.mkdir(parents=True, exist_ok=True)
        p = where / "claude"
        p.write_text(body % version if "%s" in body else body)
        p.chmod(0o755)
        return p

    def test_pinned(self):
        c = self.app.claude_status()
        self.assertEqual((c["path"], c["version"], c["override"]), (str(self.pinned), "2.1.332", False))

    def test_home_override_wins_and_is_reported(self):
        override = self.fake(self.home / ".local" / "bin", "2.1.337")
        c = self.app.claude_status()
        self.assertTrue(c["override"])
        self.assertEqual((c["path"], c["version"]), (str(override), "2.1.337"))
        self.assertEqual(c["pinnedVersion"], "2.1.332")
        # Removing the override falls back to the image's binary.
        override.unlink()
        self.assertFalse(self.app.claude_status()["override"])

    def test_bun_and_nvm_overrides_are_seen(self):
        # The entrypoint puts these on the agents' PATH; the console must as well.
        for where in (self.home / ".bun" / "bin", self.home / ".nvm" / "versions" / "node" / "v22.0.0" / "bin"):
            with self.subTest(str(where)):
                override = self.fake(where, "9.9.9")
                c = self.app.claude_status()
                self.assertEqual((c["path"], c["override"]), (str(override), True))
                override.unlink()

    def test_symlink_to_the_image_binary_is_not_an_override(self):
        link_dir = self.home / ".local" / "bin"
        link_dir.mkdir(parents=True)
        (link_dir / "claude").symlink_to(self.pinned)
        c = self.app.claude_status()
        self.assertEqual((c["path"], c["override"]), (str(link_dir / "claude"), False))

    def test_failing_version_is_cached(self):
        broken = self.fake(self.home / ".local" / "bin", "", body="#!/bin/sh\necho run >> \"$(dirname \"$0\")/calls\"\nexit 1\n")
        calls = broken.parent / "calls"
        for _ in range(3):
            self.assertIsNone(self.app.claude_status()["version"])
        self.assertEqual(calls.read_text().count("run"), 1)

    def test_image_without_claude(self):
        self.pinned.unlink()
        c = self.app.claude_status()
        self.assertEqual((c["installed"], c["override"], c["pinnedPresent"]), (False, False, False))
        # ... but a binary the operator put in the home is still an override.
        self.fake(self.home / ".local" / "bin", "2.1.337")
        c = self.app.claude_status()
        self.assertEqual((c["installed"], c["override"], c["pinnedVersion"]), (True, True, None))

    def test_pinned_not_executable(self):
        self.pinned.chmod(0o644)
        c = self.app.claude_status()
        self.assertEqual((c["installed"], c["pinnedPresent"]), (False, True))


# --- the agents page ----------------------------------------------------------------

LATEST = {
    "https://downloads.claude.ai/claude-code-releases/latest": b"2.1.358\n",
    "https://releases.openai.com/codex/channels/latest": b'{"tag_name": "rust-v0.180.0"}',
    "https://opencode.ai/update/api/latest/cli/npm": b'{"channel": "latest", "version": "2.7.0"}',
    "https://registry.npmjs.org/@google%2fgemini-cli/latest": b'{"version": "0.74.1"}',
    "https://pypi.org/pypi/mistral-vibe/json": b'{"info": {"version": "3.2.10"}}',
}

# An installer that records its arguments and the environment it got, and installs a fake agent.
FAKE_INSTALLER = b"""#!/bin/sh
printf '%s\\n' "$*" > "$HOME/installer-args"
env > "$HOME/installer-env"
mkdir -p "$HOME/.local/bin"
printf '#!/bin/sh\\necho "9.9.9 (fake)"\\n' > "$HOME/.local/bin/claude"
chmod +x "$HOME/.local/bin/claude"
echo installed
"""


class AgentsTests(unittest.TestCase):
    """The commands each action runs, without running any real installer."""

    def setUp(self):
        import agents
        self.agents = agents
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        self.fetched = []
        self.held = (agents.HOME, agents.FETCH, {k: os.environ.get(k) for k in
                                                  ("DISABLE_UPDATES", "CODEX_RELEASE", "VERSION",
                                                   "DISABLE_AUTOUPDATER", "OPENCODE_DISABLE_AUTOUPDATE")})
        agents.HOME = self.home
        agents.FETCH = self.fetch
        agents._LATEST.clear()
        agents.JOBS = agents.Jobs()

    def tearDown(self):
        self.agents.HOME, self.agents.FETCH, env = self.held
        for k, v in env.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        self.tmp.cleanup()

    def fetch(self, url, limit=0):
        self.fetched.append(url)
        if url in LATEST:
            return LATEST[url]
        if url == self.agents.CLAUDE_INSTALLER:
            return FAKE_INSTALLER
        raise OSError(f"no network in the tests: {url}")

    def argv(self, agent, action, version):
        steps = self.agents.plan(agent, action, version)
        return [[s.script if a == self.agents.SCRIPT else a for a in s.argv] for s in steps if s.argv]

    def test_latest_is_resolved_to_a_number_first(self):
        resolve = self.agents.resolve_version
        self.assertEqual([resolve(a, "") for a in ("claude", "codex", "opencode", "gemini", "vibe")],
                         ["2.1.358", "0.180.0", "2.7.0", "0.74.1", "3.2.10"])
        self.assertEqual(resolve("codex", "0.179.1"), "0.179.1")
        self.assertEqual(resolve("codex", "v0.179.1"), "0.179.1")
        self.assertEqual(resolve("codex", "0.181.0-alpha.2"), "0.181.0-alpha.2")
        self.assertEqual(resolve("opencode", "0.0.0-beta-17236"), "0.0.0-beta-17236")
        self.assertEqual(self.fetched, list(LATEST))

    def test_the_command_of_each_agent(self):
        local, bin_dir = str(self.home / ".local"), self.home / ".local/bin"
        cases = {
            "claude": [["bash", "https://claude.ai/install.sh", "2.1.358"]],
            "codex": [["sh", "https://chatgpt.com/codex/install.sh", "--release", "0.180.0"]],
            "opencode": [["bash", "https://opencode.ai/install", "--version", "2.7.0"]],
            "gemini": [[str(bin_dir / "npm"), "install", "-g", "--prefix", local, "@google/gemini-cli@0.74.1"]],
            "vibe": [["sh", "https://astral.sh/uv/install.sh"],
                     [str(bin_dir / "uv"), "python", "install", "cpython-3.14"],
                     [str(bin_dir / "uv"), "tool", "install", "--force", "--python", "cpython-3.14+gil",
                      "mistral-vibe==3.2.10"]],
        }
        for agent, expected in cases.items():
            for action in ("install", "update"):
                with self.subTest(agent=agent, action=action):
                    version = self.agents.resolve_version(agent, "")
                    self.assertEqual(self.argv(agent, action, version), expected)
        gemini = self.agents.plan("gemini", "install", "0.74.1")
        self.assertEqual([s.func for s in gemini], ["node", "gemini-settings", None])
        self.assertEqual(self.agents.plan("claude", "remove")[0].func, "remove")
        self.assertEqual(self.agents.plan("claude", "remove", purge=True)[0].func, "remove-all")

    def test_channels_and_options_are_refused(self):
        for agent in ("codex", "claude", "opencode", "gemini", "vibe"):
            for version in ("latest", "stable", "", "--release", "1.2", "1.2.3 --force", "1.2.3;id",
                            "2.1.0+abc"):
                with self.subTest(agent=agent, version=version):
                    with self.assertRaises(self.agents.Refused):
                        self.agents.plan(agent, "install", version)
        with self.assertRaises(self.agents.Refused):
            self.agents.resolve_version("codex", "latest")
        d = self.agents.JOBS.start("codex", "install", "latest", False, "op@example.com")
        self.assertFalse(d["ok"])
        self.assertIn("never a channel", d["error"])
        self.assertEqual(self.agents.JOBS.snapshot()["status"], "idle")

    def test_one_action_at_a_time(self):
        with self.agents.JOBS.lock:
            self.agents.JOBS.state = {"status": "running", "agent": "claude"}
        d = self.agents.JOBS.start("codex", "install", "", False, "op@example.com")
        self.assertEqual((d["ok"], self.agents.JOBS.snapshot()["agent"]), (False, "claude"))

    def test_a_latest_that_is_not_a_number_is_refused(self):
        LATEST_BAD = {**LATEST, "https://releases.openai.com/codex/channels/latest": b'{"tag_name": "latest"}'}
        self.agents.FETCH = lambda url, limit=0: LATEST_BAD[url]
        with self.assertRaises(self.agents.Refused):
            self.agents.resolve_version("codex", "")

    def test_installer_environment(self):
        os.environ.update(DISABLE_UPDATES="1", CODEX_RELEASE="latest", VERSION="0.0.1",
                          DISABLE_AUTOUPDATER="1")
        env = self.agents.installer_env()
        for name in ("DISABLE_UPDATES", "CODEX_RELEASE", "VERSION"):
            self.assertNotIn(name, env)
        self.assertEqual(env["DISABLE_AUTOUPDATER"], "1")
        self.assertEqual(env["HOME"], str(self.home))
        self.assertEqual(env["PATH"].split(":")[0], str(self.home / ".local/bin"))

    def wait(self):
        for _ in range(200):
            job = self.agents.JOBS.snapshot()
            if job["status"] != "running":
                return job
            time.sleep(0.05)
        self.fail("the job did not finish")

    def test_install_runs_the_installer_without_disable_updates(self):
        os.environ.update(DISABLE_UPDATES="1", DISABLE_AUTOUPDATER="1")
        d = self.agents.JOBS.start("claude", "install", "", False, "op@example.com")
        self.assertTrue(d["ok"])
        job = self.wait()
        self.assertEqual((job["status"], job["version"]), ("done", "2.1.358"), job)
        self.assertIn("installed", job["log"])
        self.assertEqual((self.home / "installer-args").read_text().strip(), "2.1.358")
        env = (self.home / "installer-env").read_text().splitlines()
        self.assertNotIn("DISABLE_UPDATES=1", env)
        self.assertIn("DISABLE_AUTOUPDATER=1", env)
        s = self.agents.status()
        claude = next(a for a in s["agents"] if a["id"] == "claude")
        self.assertEqual((claude["installed"], claude["version"], claude["latest"]), (True, "9.9.9", "2.1.358"))
        self.assertEqual(claude["autoUpdate"]["state"], "off")

    def test_a_failing_step_is_reported(self):
        self.agents.FETCH = lambda url, limit=0: (LATEST[url] if url in LATEST
                                                  else b"#!/bin/sh\necho broken\nexit 3\n")
        self.agents.JOBS.start("opencode", "update", "2.6.0", False, "op@example.com")
        job = self.wait()
        self.assertEqual(job["status"], "error")
        self.assertIn("code 3", job["error"])
        self.assertIn("broken", job["log"])

    def test_an_unexpected_error_still_ends_the_action(self):
        def crash(out, tmp):
            raise KeyError("boom")
        held, self.agents.install_node = self.agents.install_node, crash
        try:
            self.agents.JOBS.start("gemini", "install", "0.74.1", False, "op@example.com")
            job = self.wait()
        finally:
            self.agents.install_node = held
        self.assertEqual(job["status"], "error")
        self.assertTrue(self.agents.JOBS.start("gemini", "remove", "", False, "op@example.com")["ok"])
        self.assertEqual(self.wait()["status"], "done")

    def test_gemini_settings_are_written_and_kept(self):
        path = self.home / ".gemini" / "settings.json"
        self.agents.write_gemini_settings(lambda line: None)
        self.assertEqual(json.loads(path.read_text()), {"general": {"enableAutoUpdate": False}})
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        path.write_text(json.dumps({"general": {"vimMode": True, "enableAutoUpdate": True},
                                    "ui": {"theme": "x"}}))
        self.agents.write_gemini_settings(lambda line: None)
        self.assertEqual(json.loads(path.read_text()),
                         {"general": {"vimMode": True, "enableAutoUpdate": False}, "ui": {"theme": "x"}})
        self.assertEqual(self.agents.auto_update("gemini")["state"], "off")
        path.write_text("{not json")
        with self.assertRaises(self.agents.StepFailed):
            self.agents.write_gemini_settings(lambda line: None)
        self.assertEqual(path.read_text(), "{not json")

    def test_node_is_checked_against_shasums(self):
        import io as _io
        import tarfile as _tarfile
        buf = _io.BytesIO()
        with _tarfile.open(fileobj=buf, mode="w:xz") as tar:
            for name, body in (("bin/node", b"#!/bin/sh\necho v24.1.0\n"),
                               ("lib/node_modules/npm/bin/npm-cli.js", b"#!/bin/sh\n")):
                info = _tarfile.TarInfo(f"node-v24.1.0-linux-x64/{name}")
                info.size, info.mode = len(body), 0o755
                tar.addfile(info, _io.BytesIO(body))
            for tool in ("npm", "npx"):
                link = _tarfile.TarInfo(f"node-v24.1.0-linux-x64/bin/{tool}")
                link.type, link.linkname = _tarfile.SYMTYPE, "../lib/node_modules/npm/bin/npm-cli.js"
                tar.addfile(link)
        archive = buf.getvalue()
        name = "node-v24.1.0-linux-x64.tar.xz"
        digest = hashlib.sha256(archive).hexdigest()
        files = {
            "https://nodejs.org/dist/index.json": json.dumps(
                [{"version": "v25.0.0", "lts": False}, {"version": "v24.1.0", "lts": "Krypton"}]).encode(),
            "https://nodejs.org/dist/v24.1.0/SHASUMS256.txt": f"{'0' * 64}  other.tar.xz\n{digest}  {name}\n".encode(),
            f"https://nodejs.org/dist/v24.1.0/{name}": archive,
        }

        def download(url, dest, limit):
            dest.write_bytes(files[url])
            return hashlib.sha256(files[url]).hexdigest()
        self.agents.FETCH = lambda url, limit=0: files[url]
        held = self.agents.node_arch, self.agents.DOWNLOAD
        self.agents.node_arch, self.agents.DOWNLOAD = (lambda: "x64"), download
        tmp = self.home / "tmp"
        tmp.mkdir()
        try:
            self.agents.install_node(lambda line: None, tmp)
            node = self.home / ".local/bin/node"
            self.assertEqual(os.readlink(node), "../share/node/bin/node")
            self.assertTrue(os.access(node, os.X_OK))
            self.assertTrue((self.home / ".local/bin/npm").resolve().name == "npm-cli.js")
            # A wrong checksum installs nothing.
            files[f"https://nodejs.org/dist/v24.1.0/{name}"] = archive + b"x"
            (self.home / ".local/share/node/marker").write_text("old")
            with self.assertRaises(self.agents.StepFailed):
                self.agents.install_node(lambda line: None, tmp)
            self.assertTrue((self.home / ".local/share/node/marker").exists())
            self.assertEqual(list(tmp.iterdir()), [])
        finally:
            self.agents.node_arch, self.agents.DOWNLOAD = held

    def test_remove_keeps_the_login_unless_asked(self):
        for rel in (".local/bin/codex", ".codex/packages/standalone/x", ".codex/auth.json"):
            (self.home / rel).parent.mkdir(parents=True, exist_ok=True)
            (self.home / rel).write_text("x")
        out = []
        self.agents.remove(self.agents.AGENTS["codex"], False, out.append)
        self.assertFalse((self.home / ".local/bin/codex").exists())
        self.assertFalse((self.home / ".codex/packages").exists())
        self.assertTrue((self.home / ".codex/auth.json").exists())
        self.agents.remove(self.agents.AGENTS["codex"], True, out.append)
        self.assertFalse((self.home / ".codex").exists())

    def test_codex_auto_update_follows_its_installer(self):
        self.assertEqual(self.agents.auto_update("codex")["state"], "off")
        marker = self.home / ".codex/packages/standalone/auto-update-version"
        marker.parent.mkdir(parents=True)
        marker.write_text("0.180.0")
        self.assertEqual(self.agents.auto_update("codex")["state"], "on")
        self.assertEqual(self.agents.auto_update("vibe")["state"], "not verified")


class QrTests(unittest.TestCase):
    def test_real_cli_qr(self):
        import app
        svg = app.qr_svg(json.loads((HERE / "qr-mobile.json").read_text()))
        self.assertTrue(svg.startswith("<svg"))
        # A QR code is square, and its finder pattern starts with a 7-module dark run.
        rows = {}
        for part in svg.split("<rect ")[2:]:
            attrs = dict(a.split("=") for a in part.split("/>")[0].split())
            y = int(attrs["y"].strip('"'))
            rows.setdefault(y, []).append((int(attrs["x"].strip('"')), int(attrs["width"].strip('"'))))
        height = max(rows) - min(rows) + 1
        width = max(x + w for r in rows.values() for x, w in r) - min(x for r in rows.values() for x, _ in r)
        self.assertEqual(width, height)
        self.assertIn(7, [w for _, w in rows[min(rows)]])


if __name__ == "__main__":
    unittest.main()
