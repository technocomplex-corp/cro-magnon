"""
The console's Agents page: the five coding agents, installed in the home on demand.

Decided by the owner (docs/orca-server-image.md, "Versions and updates"): no agent updates by
itself. Each one is installed on the home volume by its publisher's official installer, at the
version the user chooses (the latest by default), and stays at that version until the user clicks
*Update*. Nothing here runs without a click, and every action is logged.

Always an explicit version: the latest is looked up first, at the publisher's own source, and the
installer is called with that number, never with a channel (`latest`, `stable`). For Codex only
that keeps its own updates off: its installer arms them only for the `latest` channel.

The other automatic updates are off by other means: the chart sets DISABLE_AUTOUPDATER (Claude
Code) and OPENCODE_DISABLE_AUTOUPDATE (OpenCode); this module writes Gemini CLI's setting. Mistral
Vibe's behaviour is not verified yet, and the page says so.

DISABLE_UPDATES would also block `claude install`, which Claude Code's installer runs: the image
does not set it (the AppImage image did), and the installers run without it whoever sets it.

Stdlib only.
"""
from __future__ import annotations

import hashlib
import json
import os
import platform
import re
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path

HOME = Path(os.environ.get("HOME", "/srv/orca"))

# X.Y.Z with an optional pre-release (Codex's 1.2.3-alpha.1, OpenCode's 0.0.0-beta-17236): what
# every installer accepts; no build metadata (+...), which Claude Code's refuses.
VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z][0-9A-Za-z.-]{0,40})?$")
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07]*\x07")
OUTPUT_VERSION_RE = re.compile(r"\d+\.\d+\.\d+[0-9A-Za-z.+-]*")

# Variables an installer must not inherit: DISABLE_UPDATES blocks `claude install` (Claude Code's
# installer runs it); CODEX_RELEASE and VERSION are read by Codex's and OpenCode's installers as
# the version to install, and the version is always the one given on their command line.
STRIPPED_ENV = ("DISABLE_UPDATES", "CODEX_RELEASE", "VERSION")

STEP_TIMEOUT = 20 * 60
LOG_LINES = 200
LATEST_TTL = 15 * 60

CLAUDE_INSTALLER = "https://claude.ai/install.sh"
CODEX_INSTALLER = "https://chatgpt.com/codex/install.sh"
OPENCODE_INSTALLER = "https://opencode.ai/install"
UV_INSTALLER = "https://astral.sh/uv/install.sh"
NODE_DIST = "https://nodejs.org/dist"
GEMINI_PACKAGE = "@google/gemini-cli"
VIBE_PACKAGE = "mistral-vibe"
# Vibe runs on the GIL build of Python 3.14, as its own installer asks uv for: since 3.14, uv may
# pick a free-threaded interpreter, for which its dependencies ship no wheels.
VIBE_PYTHON = "cpython-3.14"


def log(msg: str) -> None:
    print(f"[console] {msg}", file=sys.stderr, flush=True)


def http_get(url: str, limit: int = 4 << 20, timeout: int = 15) -> bytes:
    req = urllib.request.Request(url, headers={"User-Agent": "orca-console"})
    with urllib.request.urlopen(req, timeout=timeout) as r:  # noqa: S310 (https URLs only)
        data = r.read(limit + 1)
    if len(data) > limit:
        raise ValueError(f"{url}: answer larger than {limit} bytes")
    return data


def http_download(url: str, dest: Path, limit: int, timeout: int = 60) -> str:
    """Stream url into dest (not in memory: the console's memory is small); its SHA-256."""
    digest, size = hashlib.sha256(), 0
    req = urllib.request.Request(url, headers={"User-Agent": "orca-console"})
    with urllib.request.urlopen(req, timeout=timeout) as r, open(dest, "wb") as f:  # noqa: S310
        while chunk := r.read(1 << 20):
            size += len(chunk)
            if size > limit:
                raise ValueError(f"{url}: larger than {limit} bytes")
            digest.update(chunk)
            f.write(chunk)
    return digest.hexdigest()


# Replaced by the tests.
FETCH = http_get
DOWNLOAD = http_download


# --- the agents ---------------------------------------------------------------

def _claude_latest() -> str:
    # The installer's own lookup (install.sh reads the same file).
    return FETCH("https://downloads.claude.ai/claude-code-releases/latest").decode().strip()


def _codex_latest() -> str:
    # The `latest` channel's release, where the installer resolves it; its tag is rust-v<version>.
    tag = json.loads(FETCH("https://releases.openai.com/codex/channels/latest")).get("tag_name", "")
    return tag[len("rust-v"):] if tag.startswith("rust-v") else ""


def _opencode_latest() -> str:
    # The installer's own lookup.
    return json.loads(FETCH("https://opencode.ai/update/api/latest/cli/npm")).get("version", "")


def _gemini_latest() -> str:
    return json.loads(FETCH("https://registry.npmjs.org/@google%2fgemini-cli/latest")).get("version", "")


def _vibe_latest() -> str:
    return json.loads(FETCH("https://pypi.org/pypi/mistral-vibe/json")).get("info", {}).get("version", "")


@dataclass(frozen=True)
class Agent:
    id: str
    name: str
    binary: str                 # relative to the home: installed when it exists
    program: tuple[str, ...]    # what *Remove* deletes
    data: tuple[str, ...]       # its login, settings and history: deleted only when asked
    login: tuple[str, ...]      # any of them present: signed in
    latest: object = field(repr=False, default=None)
    signin: str = ""


AGENTS = {a.id: a for a in (
    Agent("claude", "Claude Code", ".local/bin/claude",
          program=(".local/bin/claude", ".local/share/claude"),
          data=(".claude", ".claude.json"),
          login=(".claude/.credentials.json",), latest=_claude_latest,
          signin="In the desktop app: Settings → AI Provider Accounts → Add account."),
    Agent("codex", "Codex", ".local/bin/codex",
          program=(".local/bin/codex", ".codex/packages"),
          data=(".codex",),
          login=(".codex/auth.json",), latest=_codex_latest,
          signin="In the desktop app: Settings → AI Provider Accounts → Add account."),
    Agent("opencode", "OpenCode", ".opencode/bin/opencode",
          program=(".opencode/bin",),
          data=(".local/share/opencode", ".config/opencode"),
          login=(".local/share/opencode/auth.json",), latest=_opencode_latest,
          signin="In a terminal on the server: opencode auth login."),
    Agent("gemini", "Gemini CLI", ".local/bin/gemini",
          program=(".local/bin/gemini", ".local/lib/node_modules/@google/gemini-cli"),
          data=(".gemini",),
          login=(".gemini/oauth_creds.json",), latest=_gemini_latest,
          signin="In a terminal on the server: gemini, then /auth."),
    Agent("vibe", "Mistral Vibe", ".local/bin/vibe",
          program=(".local/bin/vibe", ".local/bin/vibe-acp", ".local/bin/vibe-app-server",
                   ".local/share/uv/tools/mistral-vibe"),
          data=(".vibe",),
          login=(".vibe/.env", ".vibe/oidc_tokens.json", ".vibe/oidc_tokens.sealed.json"),
          latest=_vibe_latest,
          signin="In a terminal on the server: vibe (a Mistral account or an API key)."),
)}
ACTIONS = ("install", "update", "remove")


class Refused(ValueError):
    """A request the console does not run: its message is shown to the user."""


def check_version(version: str) -> str:
    """An explicit release number, never a channel or an option."""
    if not isinstance(version, str) or not VERSION_RE.match(version):
        raise Refused(f"“{version}” is not a version number (such as 1.2.3): the installers are "
                      "always given an explicit release, never a channel such as latest.")
    return version


def resolve_version(agent_id: str, requested: str | None) -> str:
    """The version to install: the one typed in, or the latest looked up now, as a number."""
    requested = (requested or "").strip()
    if requested:
        return check_version(requested.removeprefix("v"))
    try:
        latest = AGENTS[agent_id].latest()
    except Exception as exc:  # noqa: BLE001 (network, JSON: all mean "unknown")
        raise Refused(f"Cannot look up {AGENTS[agent_id].name}'s latest release: {exc}") from exc
    if not latest or not VERSION_RE.match(latest):
        raise Refused(f"{AGENTS[agent_id].name}'s latest release is not a version number: {latest!r}.")
    return latest


# --- what each action runs ----------------------------------------------------

SCRIPT = "{installer}"       # in a Step's argv: the downloaded installer's path


@dataclass
class Step:
    label: str
    argv: list[str] | None = None
    script: str | None = None       # an installer to download, run as SCRIPT in argv
    func: str | None = None         # one of this module's own steps (STEP_FUNCS)
    skip_if: str | None = None      # relative to the home: the step is skipped when it exists

    def describe(self) -> str:
        if self.func:
            return self.label
        argv = [self.script if a == SCRIPT else a for a in self.argv or []]
        return " ".join(argv)


def plan(agent_id: str, action: str, version: str | None = None, purge: bool = False) -> list[Step]:
    """The steps of an action. Install and update take an explicit version (see resolve_version)."""
    if agent_id not in AGENTS:
        raise Refused("Unknown agent.")
    if action not in ACTIONS:
        raise Refused("Unknown action.")
    if action == "remove":
        return [Step("Delete the program" + (", its login and its history" if purge else ""),
                     func="remove-all" if purge else "remove")]
    v = check_version(version or "")
    local = str(HOME / ".local")
    if agent_id == "claude":
        return [Step("Claude Code's installer", ["bash", SCRIPT, v], script=CLAUDE_INSTALLER)]
    if agent_id == "codex":
        # Never the latest channel: only then does the installer arm Codex's own updates.
        return [Step("Codex's installer", ["sh", SCRIPT, "--release", v], script=CODEX_INSTALLER)]
    if agent_id == "opencode":
        return [Step("OpenCode's installer", ["bash", SCRIPT, "--version", v], script=OPENCODE_INSTALLER)]
    if agent_id == "gemini":
        return [
            Step("Node.js LTS into ~/.local/share/node", func="node", skip_if=".local/bin/npm"),
            Step("general.enableAutoUpdate: false in ~/.gemini/settings.json", func="gemini-settings"),
            Step("npm", [str(HOME / ".local/bin/npm"), "install", "-g", "--prefix", local,
                         f"{GEMINI_PACKAGE}@{v}"]),
        ]
    # vibe
    uv = str(HOME / ".local/bin/uv")
    return [
        Step("uv's installer", ["sh", SCRIPT], script=UV_INSTALLER, skip_if=".local/bin/uv"),
        Step("uv python", [uv, "python", "install", VIBE_PYTHON]),
        Step("uv tool", [uv, "tool", "install", "--force", "--python", f"{VIBE_PYTHON}+gil",
                         f"{VIBE_PACKAGE}=={v}"]),
    ]


def installer_env() -> dict:
    """The installers' environment: the console's, without STRIPPED_ENV, the home's bin first."""
    env = {k: v for k, v in os.environ.items() if k not in STRIPPED_ENV}
    bin_dir = str(HOME / ".local/bin")
    path = env.get("PATH", "/usr/local/bin:/usr/bin:/bin")
    env.update(HOME=str(HOME), PATH=path if path.split(":")[0] == bin_dir else f"{bin_dir}:{path}",
               NO_COLOR="1", TERM="dumb", npm_config_update_notifier="false",
               # uv's installer: ~/.local/bin is already on the agents' PATH.
               UV_NO_MODIFY_PATH="1")
    return env


# --- the module's own steps -----------------------------------------------------

class StepFailed(RuntimeError):
    pass


def _write_json(path: Path, data: dict) -> None:
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)


def gemini_settings_path() -> Path:
    return HOME / ".gemini" / "settings.json"


def write_gemini_settings(out) -> None:
    """general.enableAutoUpdate: false, the rest of the file kept."""
    path = gemini_settings_path()
    data: object = {}
    if path.exists():
        try:
            data = json.loads(path.read_text() or "{}")
        except (OSError, ValueError) as exc:
            raise StepFailed(f"{path} cannot be read as JSON ({exc}): fix or delete it.") from exc
    if not isinstance(data, dict) or not isinstance(data.get("general", {}), dict):
        raise StepFailed(f"{path} is not a settings object: fix or delete it.")
    data.setdefault("general", {})["enableAutoUpdate"] = False
    _write_json(path, data)
    out(f"{path}: general.enableAutoUpdate = false")


def node_arch() -> str:
    machine = platform.machine().lower()
    arch = {"x86_64": "x64", "amd64": "x64", "aarch64": "arm64", "arm64": "arm64"}.get(machine)
    if not arch:
        raise StepFailed(f"No Node.js build for this machine ({machine}).")
    return arch


def install_node(out, tmp: Path) -> None:
    """The current Node.js LTS from nodejs.org, checked against its SHASUMS256.txt, into
    ~/.local/share/node, with node, npm and npx linked into ~/.local/bin."""
    index = json.loads(FETCH(f"{NODE_DIST}/index.json", limit=16 << 20))
    release = next((r for r in index if r.get("lts")), None)
    version = (release or {}).get("version", "")
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", version):
        raise StepFailed(f"No Node.js LTS release found at {NODE_DIST}/index.json.")
    name = f"node-{version}-linux-{node_arch()}.tar.xz"
    out(f"Node.js {version} ({release.get('lts')}): {NODE_DIST}/{version}/{name}")
    sums = FETCH(f"{NODE_DIST}/{version}/SHASUMS256.txt").decode()
    expected = next((line.split()[0] for line in sums.splitlines()
                     if line.split()[1:] == [name]), None)
    if not expected:
        raise StepFailed(f"{name} is not in SHASUMS256.txt.")
    archive = tmp / name
    actual = DOWNLOAD(f"{NODE_DIST}/{version}/{name}", archive, 256 << 20)
    if actual != expected:
        archive.unlink(missing_ok=True)
        raise StepFailed(f"{name}: SHA-256 {actual}, expected {expected}. Nothing installed.")
    out(f"SHA-256 checked: {actual}")

    share = HOME / ".local" / "share"
    share.mkdir(parents=True, exist_ok=True)
    target = share / "node"
    staging = Path(tempfile.mkdtemp(prefix=".node-", dir=share))
    try:
        with tarfile.open(archive, mode="r:xz") as tar:
            members = []
            for m in tar.getmembers():
                parts = m.name.split("/", 1)
                if len(parts) < 2 or not parts[1]:
                    continue                                # the top directory itself
                m.name = parts[1]
                members.append(m)
            tar.extractall(staging, members=members, filter="data")
        if not (staging / "bin" / "node").is_file():
            raise StepFailed(f"{name} has no bin/node.")
        old = None
        if target.exists() or target.is_symlink():
            old = share / f".node-old-{os.getpid()}"
            os.replace(target, old)
        try:
            os.replace(staging, target)
        except OSError:
            if old:
                os.replace(old, target)                     # the previous Node.js stays
            raise
        if old:
            shutil.rmtree(old, ignore_errors=True)
    finally:
        shutil.rmtree(staging, ignore_errors=True)
        archive.unlink(missing_ok=True)
    bin_dir = HOME / ".local" / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    for tool in ("node", "npm", "npx"):
        link = bin_dir / tool
        if link.is_symlink() or link.exists():
            link.unlink()
        link.symlink_to(Path("..") / "share" / "node" / "bin" / tool)
    out(f"Node.js {version} in {target}; node, npm and npx linked into {bin_dir}")


def remove(agent: Agent, purge: bool, out) -> None:
    for rel in agent.program + (agent.data if purge else ()):
        path = HOME / rel
        if path.is_symlink() or path.is_file():
            path.unlink()
        elif path.is_dir():
            shutil.rmtree(path)
        else:
            continue
        out(f"deleted {path}")
    if not purge and any((HOME / rel).exists() for rel in agent.data):
        out("Its login and history are kept: " + ", ".join(f"~/{rel}" for rel in agent.data))


# --- running an action ------------------------------------------------------------

class Jobs:
    """One action at a time, in a thread; its state and the tail of its output for the page."""

    def __init__(self):
        self.lock = threading.Lock()
        self.state: dict = {"status": "idle"}
        self.thread: threading.Thread | None = None

    def snapshot(self) -> dict:
        with self.lock:
            s = dict(self.state)
            s["log"] = list(s.get("log") or [])[-60:]
            return s

    def _out(self, line: str) -> None:
        line = ANSI_RE.sub("", line).split("\r")[-1].rstrip()
        if not line:
            return
        with self.lock:
            lines = self.state.setdefault("log", [])
            lines.append(line[:500])
            del lines[:-LOG_LINES]

    def start(self, agent_id: str, action: str, version: str | None, purge: bool, who: str) -> dict:
        if agent_id not in AGENTS:
            return {"ok": False, "error": "Unknown agent."}
        if action not in ACTIONS:
            return {"ok": False, "error": "Unknown action."}
        version = (version or "").strip()
        if version and action != "remove":
            try:
                check_version(version.removeprefix("v"))
            except Refused as exc:
                return {"ok": False, "error": str(exc)}
        with self.lock:
            if self.state.get("status") == "running":
                return {"ok": False, "error": "Another action is running: wait for it to finish."}
            self.state = {"status": "running", "agent": agent_id, "action": action,
                          "requested": version or ("latest" if action != "remove" else ""),
                          "purge": bool(purge), "who": who, "startedAt": time.time(), "log": []}
            self.thread = threading.Thread(target=self._run, args=(agent_id, action, version,
                                                                   bool(purge), who), daemon=True)
            self.thread.start()
        what = "with its login and history" if purge else ""
        if action != "remove":
            what = version or "latest"
        log(f"{who}: agents: {action} {agent_id} {what} -> started")
        return {"ok": True, **self.snapshot()}

    def _run(self, agent_id: str, action: str, version: str, purge: bool, who: str) -> None:
        agent = AGENTS[agent_id]
        try:
            resolved = None
            if action != "remove":
                resolved = resolve_version(agent_id, version)
                with self.lock:
                    self.state["version"] = resolved
                self._out(f"{agent.name} {resolved}" + ("" if version else " (the latest)"))
            with tempfile.TemporaryDirectory(prefix="orca-agent-") as tmp:
                for step in plan(agent_id, action, resolved, purge):
                    self._step(step, agent, purge, Path(tmp), who)
        except Exception as exc:  # noqa: BLE001 (any failure must end the action, never leave it running)
            with self.lock:
                self.state.update(status="error", error=str(exc)[:500], endedAt=time.time())
            log(f"{who}: agents: {action} {agent_id} -> failed: {exc}")
            return
        with self.lock:
            self.state.update(status="done", endedAt=time.time())
        log(f"{who}: agents: {action} {agent_id}{' ' + resolved if resolved else ''} -> ok")

    def _step(self, step: Step, agent: Agent, purge: bool, tmp: Path, who: str) -> None:
        if step.skip_if and (HOME / step.skip_if).exists():
            self._out(f"== {step.label}: already there (~/{step.skip_if})")
            return
        self._out(f"== {step.describe()}")
        log(f"{who}: agents: {agent.id}: {step.describe()}")
        if step.func == "node":
            return install_node(self._out, tmp)
        if step.func == "gemini-settings":
            return write_gemini_settings(self._out)
        if step.func in ("remove", "remove-all"):
            return remove(agent, step.func == "remove-all", self._out)
        argv = list(step.argv or [])
        if step.script:
            script = tmp / "installer"
            script.write_bytes(FETCH(step.script, limit=16 << 20))
            argv = [str(script) if a == SCRIPT else a for a in argv]
        self._exec(argv, tmp)

    def _exec(self, argv: list[str], cwd: Path) -> None:
        try:
            proc = subprocess.Popen(argv, cwd=cwd, env=installer_env(), stdin=subprocess.DEVNULL,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                                    errors="replace", start_new_session=True)
        except OSError as exc:
            raise StepFailed(f"Cannot run {argv[0]}: {exc}") from exc

        def kill():
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                pass
        timer = threading.Timer(STEP_TIMEOUT, kill)
        timer.start()
        try:
            with proc:
                for line in proc.stdout:  # type: ignore[union-attr]
                    self._out(line)
            code = proc.returncode
        finally:
            timer.cancel()
        if code != 0:
            raise StepFailed(f"{Path(argv[0]).name} failed (code {code}): see its output.")


JOBS = Jobs()


# --- what the page shows -----------------------------------------------------------

_LATEST: dict[str, tuple[float, str | None, str | None]] = {}
_LATEST_LOCK = threading.Lock()
_INFLIGHT: dict[str, threading.Thread] = {}
_VERSIONS: dict[tuple, str | None] = {}
_VERSIONS_LOCK = threading.Lock()


def latest_versions(refresh: bool = False) -> dict[str, tuple[str | None, str | None]]:
    """Each agent's latest release (or the error), kept LATEST_TTL. Looked up in parallel, one
    lookup per agent at a time; a stale value is served at once while it is looked up again, and
    only a missing one (or a refresh asked for) is waited for."""
    now = time.time()
    wait = []
    with _LATEST_LOCK:
        for a in AGENTS:
            if not (refresh or a not in _LATEST or now - _LATEST[a][0] > LATEST_TTL):
                continue
            t = _INFLIGHT.get(a)
            if t is None:
                t = _INFLIGHT[a] = threading.Thread(target=_lookup, args=(a,), daemon=True)
                t.start()
            if refresh or a not in _LATEST:
                wait.append(t)
    for t in wait:
        t.join(20)
    with _LATEST_LOCK:
        return {a: (_LATEST[a][1], _LATEST[a][2]) if a in _LATEST else (None, "no answer yet")
                for a in AGENTS}


def _lookup(agent_id: str) -> None:
    try:
        v = AGENTS[agent_id].latest()
        value, err = (v, None) if v and VERSION_RE.match(v) else (None, f"not a version: {v!r}")
    except Exception as exc:  # noqa: BLE001 (network, JSON: all mean "unknown")
        value, err = None, str(exc)[:200]
    with _LATEST_LOCK:
        _LATEST[agent_id] = (time.time(), value, err)
        _INFLIGHT.pop(agent_id, None)


def installed_version(path: Path) -> str | None:
    """`<agent> --version`, cached per binary (its target, size and mtime), failures included."""
    try:
        real = path.resolve(strict=True)
        st = real.stat()
    except OSError:
        return None
    key = (str(real), st.st_size, st.st_mtime_ns)
    with _VERSIONS_LOCK:
        if key in _VERSIONS:
            return _VERSIONS[key]
    version = None
    try:
        out = subprocess.run([str(path), "--version"], capture_output=True, text=True,
                             timeout=20, stdin=subprocess.DEVNULL, env=installer_env()).stdout
        m = OUTPUT_VERSION_RE.search(ANSI_RE.sub("", out))
        version = m.group(0) if m else None
    except (OSError, subprocess.TimeoutExpired):
        pass
    with _VERSIONS_LOCK:
        if len(_VERSIONS) > 256:
            _VERSIONS.clear()
        _VERSIONS[key] = version
    return version


def _env_on(name: str) -> bool:
    return os.environ.get(name, "").strip().lower() in ("1", "true", "yes")


def auto_update(agent_id: str) -> dict:
    """Whether the agent's own automatic update is off, and what turns it off."""
    if agent_id == "claude":
        off = _env_on("DISABLE_AUTOUPDATER")
        return {"state": "off" if off else "on",
                "detail": "DISABLE_AUTOUPDATER=1 (the chart)" if off else "DISABLE_AUTOUPDATER is not set"}
    if agent_id == "codex":
        armed = [p for p in ("standalone", "app-server-daemon")
                 if (HOME / ".codex/packages" / p / "auto-update-version").exists()]
        return {"state": "on" if armed else "off",
                "detail": "installed from the latest channel: install a release from here"
                if armed else "installed at a release"}
    if agent_id == "opencode":
        off = _env_on("OPENCODE_DISABLE_AUTOUPDATE")
        return {"state": "off" if off else "on",
                "detail": "OPENCODE_DISABLE_AUTOUPDATE=1 (the chart)" if off
                else "OPENCODE_DISABLE_AUTOUPDATE is not set"}
    if agent_id == "gemini":
        try:
            general = json.loads(gemini_settings_path().read_text()).get("general") or {}
            off = general.get("enableAutoUpdate") is False
        except (OSError, ValueError, AttributeError):
            off = False
        return {"state": "off" if off else "on",
                "detail": "general.enableAutoUpdate: false" if off
                else "~/.gemini/settings.json: written by Install or Update"}
    return {"state": "not verified",
            "detail": "Vibe 3.x appears only to report a new version; not verified yet"}


def status(refresh: bool = False) -> dict:
    latest = latest_versions(refresh)
    agents = []
    for a in AGENTS.values():
        binary = HOME / a.binary
        installed = os.access(binary, os.X_OK)
        agents.append({
            "id": a.id, "name": a.name, "installed": installed,
            "path": str(binary), "version": installed_version(binary) if installed else None,
            "latest": latest[a.id][0], "latestError": latest[a.id][1],
            "signedIn": any((HOME / rel).exists() for rel in a.login), "signIn": a.signin,
            "autoUpdate": auto_update(a.id),
            "data": [f"~/{rel}" for rel in a.data],
        })
    node = HOME / ".local/share/node/bin/node"
    return {"ok": True, "agents": agents, "job": JOBS.snapshot(),
            "node": {"installed": os.access(node, os.X_OK),
                     "version": installed_version(node) if os.access(node, os.X_OK) else None}}
