#!/usr/bin/env python3
"""
Orca Console — a small operator UI for the Orca headless runtime.

Runs as a sidecar of the `orca` container: same image, same $HOME, same network
namespace. Pairing goes through the `orca-ide pair` CLI (it asks the runtime
running for this profile), so no Docker socket is involved.

What it does, and nothing more:
  * create pairing links (desktop app on the LAN, browser client, Orca Mobile + QR);
  * list paired devices and revoke one;
  * connect the GitHub CLI the agents use (device flow, or a token);
  * show the git SSH public key to authorise at the git host;
  * show which `claude` the agents actually run (the image's pinned one, or an override);
  * install, update and remove the coding agents in the home, on demand (agents.py).

Access control: every request except /healthz must carry a valid Cloudflare
Access JWT (see cfaccess.py). Without CF_ACCESS_TEAM_DOMAIN and CF_ACCESS_AUD the
console refuses everything: it fails closed.

Stdlib only.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agents  # noqa: E402
import cfaccess  # noqa: E402
from cfaccess import HEADER as ACCESS_HEADER, AccessDenied, Verifier  # noqa: E402

ORCA_IDE = os.environ.get("ORCA_IDE", "/opt/orca/bin/orca-ide")
PAIRING_ADDRESS = os.environ.get("ORCA_PAIRING_ADDRESS", "").strip()
PUBLIC_ADDRESS = os.environ.get("ORCA_PUBLIC_ADDRESS", "").strip()
PORT = int(os.environ.get("ORCA_CONSOLE_PORT", "8093"))
HOME = Path(os.environ.get("HOME", "/srv/orca"))
# Where the image installs its pinned Claude Code (see the Dockerfile).
CLAUDE_PINNED = Path(os.environ.get("CLAUDE_PINNED", "/usr/local/bin/claude"))
AGENT_PATH_SCRIPT = os.environ.get("ORCA_AGENT_PATH", "/usr/local/bin/orca-agent-path")
STATIC = Path(__file__).resolve().parent / "static"
VERIFIER = Verifier(os.environ.get("CF_ACCESS_TEAM_DOMAIN", ""), os.environ.get("CF_ACCESS_AUD", ""))

UUID_RE = re.compile(r"^[0-9a-fA-F-]{8,64}$")
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
MAX_BODY = 64 * 1024

# What the browser is told when a request is refused. Only INVALID_TOKEN is the
# caller's fault (401); the other two mean the console itself cannot check anyone,
# and saying "go through Cloudflare Access" there sends the operator the wrong way.
REFUSALS = {
    cfaccess.INVALID_TOKEN: (401, "Access denied: this console is reachable only through "
                                  "Cloudflare Access."),
    cfaccess.KEYS_UNAVAILABLE: (503, "The console cannot check your session right now: "
                                     "the Cloudflare Access signing keys are unavailable. "
                                     "See the container's log."),
    cfaccess.NOT_CONFIGURED: (503, "Console not configured: CF_ACCESS_TEAM_DOMAIN and "
                                   "CF_ACCESS_AUD are required."),
}


def log(msg: str) -> None:
    print(f"[console] {msg}", file=sys.stderr, flush=True)


# --- Orca CLI ----------------------------------------------------------------

def orca(*args: str, timeout: int = 30) -> dict:
    """Run `orca-ide ... --json`. Returns {"ok": bool, "result"|"error": ...}."""
    try:
        proc = subprocess.run([ORCA_IDE, *args, "--json"], capture_output=True,
                              text=True, timeout=timeout, stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        return {"ok": False, "error": "The Orca command did not answer in time."}
    except OSError as exc:
        return {"ok": False, "error": f"Cannot run orca-ide: {exc}"}
    try:
        out = json.loads(proc.stdout)
    except json.JSONDecodeError:
        detail = (proc.stderr or proc.stdout or "").strip().splitlines()
        return {"ok": False, "error": detail[-1] if detail else f"orca-ide failed (code {proc.returncode})"}
    if not out.get("ok"):
        err = out.get("error")
        return {"ok": False, "error": err.get("message") if isinstance(err, dict) else str(err)}
    return {"ok": True, "result": out.get("result") or {}}


_VERSION: str | None = None


def orca_version() -> str | None:
    global _VERSION
    if _VERSION is None:
        try:
            _VERSION = subprocess.run([ORCA_IDE, "--version"], capture_output=True, text=True,
                                      timeout=10).stdout.strip() or None
        except (OSError, subprocess.TimeoutExpired):
            return None
    return _VERSION


def qr_svg(ansi: str) -> str | None:
    """Turn the QR code the CLI draws for a terminal into an SVG.

    The CLI prints it with half-block characters: each character is two modules
    stacked (top, bottom), coloured by the current ANSI foreground / background.
    """
    fg = bg = False                     # False = light, True = dark
    rows: list[list[bool]] = []
    for line in ansi.split("\n"):
        top: list[bool] = []
        bottom: list[bool] = []
        pos = 0
        while pos < len(line):
            m = ANSI_RE.match(line, pos)
            if m:
                for code in (m.group(0)[2:-1] or "0").split(";"):
                    if code in ("0", ""):
                        fg = bg = False
                    elif code == "30":
                        fg = True
                    elif code == "37":
                        fg = False
                    elif code == "40":
                        bg = True
                    elif code == "47":
                        bg = False
                pos = m.end()
                continue
            ch = line[pos]
            pos += 1
            if ch not in " ▀▄█":
                continue
            top.append(fg if ch in "▀█" else bg)
            bottom.append(fg if ch in "▄█" else bg)
        if top:
            rows += [top, bottom]
    while rows and not any(rows[-1]):
        rows.pop()
    if not rows:
        return None
    width = max(len(r) for r in rows)
    rects = []
    for y, row in enumerate(rows):
        x = 0
        while x < len(row):
            if row[x]:
                start = x
                while x < len(row) and row[x]:
                    x += 1
                rects.append(f'<rect x="{start}" y="{y}" width="{x - start}" height="1"/>')
            else:
                x += 1
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="-2 -2 {width + 4} {len(rows) + 4}" '
            f'shape-rendering="crispEdges"><rect x="-2" y="-2" width="{width + 4}" '
            f'height="{len(rows) + 4}" fill="#fff"/><g fill="#000">{"".join(rects)}</g></svg>')


def create_link(target: str, rotate: bool) -> dict:
    if target == "browser":
        address = PUBLIC_ADDRESS
        if not address:
            return {"ok": False, "error": "ORCA_PUBLIC_ADDRESS is not set."}
    elif target in ("desktop", "mobile"):
        address = PAIRING_ADDRESS
        if not address:
            return {"ok": False, "error": "ORCA_PAIRING_ADDRESS is not set."}
    else:
        return {"ok": False, "error": "Unknown target."}
    args = ["pair", "--address", address]
    if target == "mobile":
        args.append("--mobile")
    if rotate:
        args.append("--rotate")
    out = orca(*args)
    if not out["ok"]:
        return out
    r = out["result"]
    if not r.get("available") or not r.get("pairingUrl"):
        return {"ok": False, "error": "Orca returned no pairing link."}
    link = {"target": target, "pairingUrl": r["pairingUrl"], "endpoint": r.get("endpoint"),
            "scope": r.get("scope")}
    if target == "mobile" and r.get("qr"):
        link["qrSvg"] = qr_svg(r["qr"])
    if target == "browser":
        # The web client does not read the #pairing= fragment: send the operator to
        # the page itself and have them paste the link.
        web = r.get("webClientUrl") or PUBLIC_ADDRESS
        parts = urlsplit(web)
        link["openUrl"] = f"{parts.scheme}://{parts.netloc}{parts.path or '/'}"
    return {"ok": True, "link": link}


def list_devices() -> dict:
    out = orca("pair", "devices")
    if not out["ok"]:
        return out
    devices = [
        {"deviceId": d.get("deviceId"), "name": d.get("name") or "",
         "scope": d.get("scope") or "", "pairedAt": d.get("pairedAt"),
         "lastSeenAt": d.get("lastSeenAt")}
        for d in out["result"].get("devices") or [] if d.get("deviceId")
    ]
    devices.sort(key=lambda d: (d["lastSeenAt"] or 0, d["pairedAt"] or 0), reverse=True)
    return {"ok": True, "devices": devices}


def revoke_device(device_id: str) -> dict:
    if not UUID_RE.match(device_id or ""):
        return {"ok": False, "error": "Invalid device identifier."}
    out = orca("pair", "revoke", "--device-id", device_id)
    return {"ok": out["ok"], **({} if out["ok"] else {"error": out["error"]})}


# --- GitHub CLI --------------------------------------------------------------

def gh(*args: str, stdin: str | None = None, timeout: int = 30) -> subprocess.CompletedProcess:
    return subprocess.run(["gh", *args], capture_output=True, text=True, timeout=timeout,
                          input=stdin if stdin is not None else "")


def github_status() -> dict:
    try:
        proc = gh("auth", "status", "--hostname", "github.com", "--json", "hosts")
        accounts = (json.loads(proc.stdout or "{}").get("hosts") or {}).get("github.com") or []
    except (OSError, subprocess.TimeoutExpired, json.JSONDecodeError) as exc:
        return {"installed": False, "error": str(exc)}
    active = next((a for a in accounts if a.get("active")), accounts[0] if accounts else None)
    if not active:
        return {"installed": True, "authenticated": False}
    return {
        "installed": True,
        "authenticated": active.get("state") == "success",
        "state": active.get("state"),
        "login": active.get("login"),
        "scopes": active.get("scopes") or "",
        "source": active.get("tokenSource"),
        # A GH_TOKEN in the environment wins over anything stored: the console
        # cannot change it, only the stack environment can.
        "fromEnv": active.get("tokenSource") in ("GH_TOKEN", "GITHUB_TOKEN"),
    }


class DeviceFlow:
    """`gh auth login --web` without a terminal: gh prints the one-time code and
    polls GitHub until the code is approved or expires. No prompts to answer."""

    CODE_RE = re.compile(r"\b([A-Z0-9]{4}-[A-Z0-9]{4})\b")

    def __init__(self):
        self.lock = threading.Lock()
        self.proc: subprocess.Popen | None = None
        self.state = {"status": "idle"}

    def snapshot(self) -> dict:
        with self.lock:
            return dict(self.state)

    def start(self) -> dict:
        with self.lock:
            if self.proc and self.proc.poll() is None:
                return dict(self.state)
            env = {k: v for k, v in os.environ.items() if k not in ("GH_TOKEN", "GITHUB_TOKEN")}
            env.update(NO_COLOR="1", BROWSER="true")
            try:
                self.proc = subprocess.Popen(
                    ["gh", "auth", "login", "--hostname", "github.com", "--git-protocol", "https",
                     "--skip-ssh-key", "--web", "--expiring"],
                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                    text=True, env=env)
            except OSError as exc:
                self.state = {"status": "error", "error": f"Cannot run gh: {exc}"}
                return dict(self.state)
            self.state = {"status": "starting", "startedAt": time.time()}
            threading.Thread(target=self._watch, args=(self.proc,), daemon=True).start()
            return dict(self.state)

    def cancel(self) -> dict:
        with self.lock:
            if self.proc and self.proc.poll() is None:
                self.proc.terminate()
            self.state = {"status": "idle"}
            return dict(self.state)

    def _watch(self, proc: subprocess.Popen) -> None:
        tail: list[str] = []
        for line in proc.stdout:  # type: ignore[union-attr]
            line = ANSI_RE.sub("", line).strip()
            if not line:
                continue
            tail = (tail + [line])[-6:]
            m = self.CODE_RE.search(line)
            if m and "code" in line.lower():
                with self.lock:
                    if self.proc is proc:
                        self.state = {"status": "waiting", "code": m.group(1),
                                      "url": "https://github.com/login/device"}
        code = proc.wait()
        with self.lock:
            if self.proc is not proc or self.state.get("status") == "idle":
                return                                      # cancelled or superseded
            if code == 0:
                self.state = {"status": "done"}
            else:
                self.state = {"status": "error",
                              "error": " ".join(tail[-3:]) or f"gh failed (code {code})"}
        if code == 0:
            try:
                gh("auth", "setup-git")
            except (OSError, subprocess.TimeoutExpired):
                pass                                        # the login itself succeeded


DEVICE_FLOW = DeviceFlow()


def github_token(token: str) -> dict:
    token = token.strip()
    if not token or len(token) > 512 or any(c.isspace() for c in token):
        return {"ok": False, "error": "Invalid token."}
    try:
        # --with-token reads stdin: the token never appears in argv (ps) or in a log.
        env_proc = gh("auth", "login", "--hostname", "github.com", "--git-protocol", "https",
                      "--with-token", stdin=token + "\n")
        if env_proc.returncode != 0:
            return {"ok": False, "error": (env_proc.stderr or env_proc.stdout).strip()[:300]}
        gh("auth", "setup-git")
    except (OSError, subprocess.TimeoutExpired) as exc:
        return {"ok": False, "error": f"gh did not answer: {exc}"[:300]}
    return {"ok": True}


def github_logout() -> dict:
    status = github_status()
    if not status.get("login"):
        return {"ok": True}
    try:
        proc = gh("auth", "logout", "--hostname", "github.com", "--user", status["login"])
    except (OSError, subprocess.TimeoutExpired) as exc:
        return {"ok": False, "error": f"gh did not answer: {exc}"[:300]}
    if proc.returncode != 0:
        return {"ok": False, "error": (proc.stderr or proc.stdout).strip()[:300]}
    return {"ok": True}


# --- SSH identity -------------------------------------------------------------

def ssh_identity() -> dict:
    pub = HOME / ".ssh" / "id_ed25519.pub"
    try:
        key = pub.read_text().strip()
    except OSError:
        return {"present": False}
    fingerprint = None
    try:
        fingerprint = subprocess.run(["ssh-keygen", "-lf", str(pub)], capture_output=True,
                                     text=True, timeout=5).stdout.split()[1]
    except (OSError, subprocess.TimeoutExpired, IndexError):
        pass
    return {"present": True, "publicKey": key, "fingerprint": fingerprint}


# --- Claude Code --------------------------------------------------------------
#
# The image pins a checksum-verified `claude` in /usr/local/bin, but the agents'
# PATH puts directories of the bind-mounted home first (~/.local/bin, bun, nvm):
# a binary there wins. ~/.local/bin is the supported override, and the console
# makes any override visible.
#
# This sidecar runs python3 directly, never the entrypoint that builds the
# agents' PATH, so it asks the same script (orca-agent-path) for that PATH.

_CLAUDE_VERSIONS: dict[tuple, str | None] = {}
_CLAUDE_VERSION_RE = re.compile(r"\d+\.\d+\.\d+\S*")


def agent_path() -> str:
    """The PATH the runtime gives its agents (see docker/orca-agent-path)."""
    try:
        out = subprocess.run([AGENT_PATH_SCRIPT], capture_output=True, text=True, timeout=5,
                             stdin=subprocess.DEVNULL)
        if out.returncode == 0 and out.stdout.strip():
            return out.stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        pass
    return os.environ.get("PATH", "")


def claude_version(path: str) -> str | None:
    """`claude --version`, cached per binary (path, size, mtime), failures included:
    /api/state is loaded on every action, and a binary that hangs or crashes must
    not delay the whole page each time. It is retried when the file changes."""
    try:
        st = os.stat(path)
    except OSError:
        return None
    key = (os.path.realpath(path), st.st_size, st.st_mtime_ns)
    if key not in _CLAUDE_VERSIONS:
        version = None
        try:
            out = subprocess.run([path, "--version"], capture_output=True, text=True,
                                 timeout=5, stdin=subprocess.DEVNULL).stdout
            m = _CLAUDE_VERSION_RE.search(out)
            version = m.group(0) if m else None
        except (OSError, subprocess.TimeoutExpired):
            pass
        _CLAUDE_VERSIONS[key] = version
    return _CLAUDE_VERSIONS[key]


def _same_file(a: str, b: str) -> bool:
    try:
        return os.path.samefile(a, b)
    except OSError:
        return False


def claude_status() -> dict:
    resolved = shutil.which("claude", path=agent_path())
    pinned = str(CLAUDE_PINNED) if os.access(CLAUDE_PINNED, os.X_OK) else None
    return {
        "installed": resolved is not None,
        "path": resolved,
        "version": claude_version(resolved) if resolved else None,
        "pinnedPath": str(CLAUDE_PINNED),
        # The image's binary: absent (built without Claude Code), or there but not
        # executable by this user.
        "pinnedPresent": CLAUDE_PINNED.exists(),
        "pinnedVersion": claude_version(pinned) if pinned else None,
        # Anything other than the image's binary (by identity, not by path string:
        # a symlink to it is not an override) resolving first is an override.
        "override": resolved is not None and not (pinned and _same_file(resolved, pinned)),
    }


# --- HTTP ---------------------------------------------------------------------

SECURITY_HEADERS = {
    "Content-Security-Policy": "default-src 'none'; script-src 'self'; style-src 'self'; "
                               "img-src 'self' data:; connect-src 'self'; base-uri 'none'; "
                               "form-action 'none'; frame-ancestors 'none'",
    "X-Content-Type-Options": "nosniff",
    "Referrer-Policy": "no-referrer",
    "Cache-Control": "no-store",
}
ASSETS = {"/": ("index.html", "text/html; charset=utf-8"),
          "/app.js": ("app.js", "text/javascript; charset=utf-8"),
          "/app.css": ("app.css", "text/css; charset=utf-8")}


class Handler(BaseHTTPRequestHandler):
    server_version = "orca-console"
    sys_version = ""

    def log_message(self, fmt, *args):  # access log off; auth refusals are logged below
        pass

    def _send(self, code: int, payload, ctype: str = "application/json") -> None:
        body = payload if isinstance(payload, bytes) else (
            payload.encode() if isinstance(payload, str) else json.dumps(payload).encode())
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in SECURITY_HEADERS.items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _user(self) -> dict | None:
        try:
            return VERIFIER.verify(self.headers.get(ACCESS_HEADER))
        except AccessDenied as exc:
            log(f"refused {self.command} {self.path} from {self.client_address[0]}: "
                f"{exc} [{exc.reason}]")
            code, msg = REFUSALS.get(exc.reason, REFUSALS[cfaccess.INVALID_TOKEN])
            if self.path.startswith("/api/"):
                self._send(code, {"ok": False, "error": msg, "reason": exc.reason})
            else:
                self._send(code, msg, "text/plain; charset=utf-8")
            return None

    def _json_body(self) -> dict | None:
        """POST bodies must be same-origin JSON: a cross-site form or fetch is refused."""
        if (self.headers.get("Content-Type") or "").split(";")[0].strip() != "application/json":
            self._send(415, {"ok": False, "error": "JSON attendu."})
            return None
        origin = self.headers.get("Origin")
        if not origin or urlsplit(origin).netloc != (self.headers.get("Host") or ""):
            self._send(403, {"ok": False, "error": "Origin refused."})
            return None
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = -1
        if length < 0 or length > MAX_BODY:
            self._send(413, {"ok": False, "error": "Request too large."})
            return None
        try:
            body = json.loads(self.rfile.read(length) or b"{}")
        except (json.JSONDecodeError, UnicodeDecodeError):
            body = None
        if not isinstance(body, dict):
            self._send(400, {"ok": False, "error": "JSON invalide."})
            return None
        return body

    def do_GET(self):
        path = urlsplit(self.path).path
        if path == "/healthz":
            return self._send(200, {"ok": True})
        user = self._user()
        if user is None:
            return
        if path in ASSETS:
            name, ctype = ASSETS[path]
            return self._send(200, (STATIC / name).read_bytes(), ctype)
        if path == "/api/state":
            return self._send(200, {
                "ok": True,
                "user": user.get("email") or user.get("sub"),
                "orcaVersion": orca_version(),
                "pairingAddress": PAIRING_ADDRESS,
                "publicAddress": PUBLIC_ADDRESS,
                "devices": list_devices(),
                "github": github_status(),
                "githubLogin": DEVICE_FLOW.snapshot(),
                "ssh": ssh_identity(),
                "claude": claude_status(),
            })
        if path == "/api/github/login":
            return self._send(200, {"ok": True, **DEVICE_FLOW.snapshot()})
        if path == "/api/agents":
            return self._send(200, agents.status(refresh="refresh=1" in (urlsplit(self.path).query or "")))
        if path == "/api/agents/job":
            return self._send(200, {"ok": True, **agents.JOBS.snapshot()})
        return self._send(404, {"ok": False, "error": "Not found."})

    def do_POST(self):
        path = urlsplit(self.path).path
        user = self._user()
        if user is None:
            return
        body = self._json_body()
        if body is None:
            return
        who = user.get("email") or user.get("sub")
        if path == "/api/pair":
            target = str(body.get("target", ""))
            out = create_link(target, bool(body.get("rotate")))
            log(f"{who}: pairing link ({target}{', rotate' if body.get('rotate') else ''}) -> "
                f"{'ok' if out['ok'] else out['error']}")
            return self._send(200, out)
        if path == "/api/devices/revoke":
            device_id = str(body.get("deviceId", ""))
            out = revoke_device(device_id)
            log(f"{who}: revoke {device_id} -> {'ok' if out['ok'] else out['error']}")
            return self._send(200, out)
        if path == "/api/github/login":
            if github_status().get("fromEnv"):
                return self._send(200, {"ok": False, "error": "GitHub is managed by GH_TOKEN."})
            log(f"{who}: GitHub device login")
            return self._send(200, {"ok": True, **DEVICE_FLOW.start()})
        if path == "/api/github/login/cancel":
            return self._send(200, {"ok": True, **DEVICE_FLOW.cancel()})
        if path == "/api/github/token":
            if github_status().get("fromEnv"):
                return self._send(200, {"ok": False, "error": "GitHub is managed by GH_TOKEN."})
            out = github_token(str(body.get("token", "")))
            log(f"{who}: GitHub token -> {'ok' if out['ok'] else 'refused'}")
            return self._send(200, out)
        if path == "/api/github/logout":
            out = github_logout()
            log(f"{who}: GitHub logout -> {'ok' if out['ok'] else out['error']}")
            return self._send(200, out)
        if path == "/api/agents/run":
            # Logged by agents.JOBS: the action, each command it runs, and its result.
            return self._send(200, agents.JOBS.start(
                str(body.get("agent", "")), str(body.get("action", "")),
                str(body.get("version") or ""), bool(body.get("purge")), who))
        return self._send(404, {"ok": False, "error": "Not found."})


def main() -> None:
    if not VERIFIER.configured:
        log("WARNING: CF_ACCESS_TEAM_DOMAIN / CF_ACCESS_AUD not set — every request will be refused")
    else:
        log(f"Cloudflare Access: issuer {VERIFIER.issuer}")
    log(f"listening on :{PORT}")
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
