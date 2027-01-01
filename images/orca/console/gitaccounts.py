"""The console's *Git accounts* page (docs/orca-server-image.md, "Git accounts").

Several accounts on several forges (GitHub, GitLab, Gitea, Forgejo), bots included, chosen per
host, organization or repository:

  * the forge CLIs sign in and hold the tokens: gh (several accounts per host, a link and a
    code), glab (one account per host, a link and a code from GitLab 17.9, or a token), and for
    Gitea and Forgejo a pasted token, also given to tea when it is installed;
  * a token no CLI can give back next to another account of the same host (a second GitLab
    account, Gitea and Forgejo) is kept in ~/.config/orca-git/tokens/<id>, mode 0600;
  * the rules (URL prefix -> account, and the commit author) are kept in
    ~/.config/orca-git/accounts.json; git asks the image's `orca-git-credential` for the hosts
    that have rules, and the longest prefix wins;
  * the forge CLIs are installed into the home from the image's catalog (forge-clis.json),
    pinned by version and SHA-256 per architecture.

The factory's forge is not managed here: its token comes from the secret store and is never
written to disk. No token is ever logged or sent back to the browser.

Stdlib only.
"""
from __future__ import annotations

import hashlib
import json
import os
import platform
import re
import shutil
import stat
import subprocess
import tarfile
import tempfile
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path
from urllib.parse import urlsplit

HOME = Path(os.environ.get("HOME", "/srv/orca"))
GIT_DIR = Path(os.environ.get("ORCA_GIT_DIR") or HOME / ".config" / "orca-git")
HELPER = os.environ.get("ORCA_GIT_CREDENTIAL", "/usr/local/bin/orca-git-credential")
CATALOG = Path(os.environ.get("ORCA_GIT_CATALOG")
               or Path(__file__).resolve().parent / "forge-clis.json")
FORGE_RUN_DIR = Path(os.environ.get("ORCA_FORGE_RUN_DIR", "/run/orca-forge"))
CLI_TIMEOUT = 30
MAX_DOWNLOAD = 256 * 1024 * 1024

FORGES = {
    # forge: (label, default host, CLI, device flow)
    "github": ("GitHub", "github.com", "gh", True),
    "gitlab": ("GitLab", "gitlab.com", "glab", True),
    "gitea": ("Gitea", "", "tea", False),
    "forgejo": ("Forgejo", "", "tea", False),
}
HOST_RE = re.compile(r"^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?(:[0-9]{1,5})?$")
LOGIN_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._\[\]-]{0,99}$")
PATH_RE = re.compile(r"^(/[A-Za-z0-9._~%+-]+)*/?$")
EMAIL_RE = re.compile(r"^[^\s@<>\"\\]+@[^\s@<>\"\\]+$")
NAME_RE = re.compile(r"^[^\x00-\x1f\x7f\"\\<>]{1,100}$")
# Each CLI's token variables: stripped, or they would answer in place of the stored accounts.
TOKEN_ENV = ("GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN",
             "GITLAB_TOKEN", "GITLAB_ACCESS_TOKEN", "OAUTH_TOKEN", "GITEA_TOKEN",
             "GITEA_SERVER_TOKEN", "GITEA_INSTANCE_URL", "GITEA_SERVER_URL")
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")

LOCK = threading.RLock()


class Refused(Exception):
    """A request the console refuses; the message is shown as is."""


# --- storage ------------------------------------------------------------------------

def _private_dir(path: Path) -> Path:
    path.mkdir(parents=True, exist_ok=True)
    os.chmod(path, 0o700)
    return path


def _write(path: Path, text: str, mode: int = 0o600) -> None:
    """Atomic: a reader (the helper) never sees half a file."""
    _private_dir(path.parent)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w") as f:
            f.write(text)
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def load() -> dict:
    try:
        data = json.loads((GIT_DIR / "accounts.json").read_text())
    except FileNotFoundError:
        data = {}
    except (OSError, json.JSONDecodeError) as exc:
        raise Refused(f"{GIT_DIR / 'accounts.json'} cannot be read ({exc}): fix or delete it.")
    if not isinstance(data, dict):
        raise Refused(f"{GIT_DIR / 'accounts.json'} is not a JSON object: fix or delete it.")
    return {"version": 1, "accounts": list(data.get("accounts") or []),
            "rules": list(data.get("rules") or [])}


def save(data: dict) -> None:
    rendered = render_gitconfig(data)              # first: a bad rule fails before anything is written
    _write(GIT_DIR / "accounts.json", json.dumps(data, indent=2) + "\n")
    write_gitconfig(data, rendered)


def token_path(account_id: str) -> Path:
    return GIT_DIR / "tokens" / account_id


def _store_token(account_id: str, token: str) -> None:
    _private_dir(GIT_DIR / "tokens")
    _write(token_path(account_id), token + "\n", 0o600)


# --- rules and git's configuration ------------------------------------------------------

def normalize_prefix(prefix: str) -> str:
    """https://host[:port][/path]: lower-case host, no default port, trailing slash or `.git`."""
    parts = urlsplit((prefix or "").strip())
    host = (parts.netloc or "").lower()
    if host.endswith(":443"):
        host = host[:-4]
    if (parts.scheme.lower() != "https" or parts.query or parts.fragment or not HOST_RE.match(host)
            or not PATH_RE.match(parts.path) or {".", ".."} & set(parts.path.split("/"))):
        raise Refused("The prefix must be an https:// URL: a host, an organization or a "
                      "repository (https://github.com/, https://github.com/acme/, "
                      "https://gitlab.example.com/team/repo).")
    path = parts.path.rstrip("/")
    if path.endswith(".git"):
        path = path[:-4]
    return f"https://{host}{path}"


def host_url(prefix: str) -> str:
    parts = urlsplit(prefix)
    return f"{parts.scheme}://{parts.netloc}"


def factory_forge_hosts() -> set[str]:
    """The factory's forge, by every address git may use for it: it keeps its own helper."""
    urls = []
    api = os.environ.get("ORCA_GITEA_API_BASE_URL", "").strip()
    if api:
        urls.append(re.sub(r"/api/v1/?$", "", api))
    for i in range(int(os.environ.get("GIT_CONFIG_COUNT", "0") or 0)):
        if os.environ.get(f"GIT_CONFIG_KEY_{i}", "").lower().endswith(".insteadof"):
            urls.append(os.environ.get(f"GIT_CONFIG_VALUE_{i}", ""))
    try:
        urls.append((FORGE_RUN_DIR / "url").read_text().strip())
    except OSError:
        pass
    host = os.environ.get("ORCA_FORGE_HOST", "").strip()
    if host:
        port = os.environ.get("ORCA_FORGE_PORT", "443").strip()
        urls.append(f"https://{host}" + ("" if port in ("", "443") else f":{port}"))
    hosts = set()
    for url in urls:
        parts = urlsplit(url)
        if parts.hostname:
            default = {"https": 443, "http": 80}.get(parts.scheme)
            hosts.add(parts.hostname.lower() + (f":{parts.port}" if parts.port and parts.port != default else ""))
    return hosts


def _gitconfig_quote(value: str) -> str:
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def render_gitconfig(data: dict, helper: str | None = None, git_dir: Path | None = None) -> tuple[str, dict]:
    """git's settings for the rules, and the author files they include: {path: text}.

    Per host with a rule: orca-git-credential is its only helper (the empty value drops the ones
    set before, such as gh's), with the path sent. Per rule with an author: an includeIf on the
    remotes' URL, the shortest prefixes first, so that the longest, included last, wins."""
    helper, git_dir = helper or HELPER, git_dir or GIT_DIR
    rules = data.get("rules") or []
    hosts = sorted({host_url(normalize_any(r["prefix"])) for r in rules})
    out = ["# Written by the Orca console (Git accounts). Do not edit: it is rewritten.\n"]
    for host in hosts:
        out.append(f'[credential "{host}"]\n\thelper =\n\thelper = {helper}\n\tuseHttpPath = true\n')
    authors = {}
    for rule in sorted(rules, key=lambda r: len(normalize_any(r["prefix"]))):
        name, email = rule.get("authorName") or "", rule.get("authorEmail") or ""
        if not name and not email:
            continue
        prefix = normalize_any(rule["prefix"])
        digest = hashlib.sha256(prefix.encode()).hexdigest()[:16]
        path = git_dir / "authors" / f"{digest}.gitconfig"
        body = "[user]\n"
        if name:
            body += f"\tname = {_gitconfig_quote(name)}\n"
        if email:
            body += f"\temail = {_gitconfig_quote(email)}\n"
        authors[str(path)] = body
        # The repository itself (with or without .git), and everything below the prefix.
        for pattern in (prefix, prefix + ".git", prefix + "/**"):
            out.append(f'[includeIf "hasconfig:remote.*.url:{pattern}"]\n\tpath = {path}\n')
    return "".join(out), authors


def normalize_any(prefix: str) -> str:
    """normalize_prefix, without its https-only check: the rules file may be edited by hand (and
    the tests use a local http:// server)."""
    parts = urlsplit(prefix.strip())
    default = {"https": 443, "http": 80}.get(parts.scheme)
    host = (parts.hostname or "") + (f":{parts.port}" if parts.port and parts.port != default else "")
    path = parts.path.rstrip("/")
    if path.endswith(".git"):
        path = path[:-4]
    return f"{parts.scheme}://{host}{path}"


def write_gitconfig(data: dict, rendered: tuple[str, dict] | None = None) -> None:
    text, authors = rendered or render_gitconfig(data)
    authors_dir = _private_dir(GIT_DIR / "authors")
    for path, body in authors.items():
        _write(Path(path), body, 0o644)
    for stale in authors_dir.glob("*.gitconfig"):
        if str(stale) not in authors:
            stale.unlink(missing_ok=True)
    config = GIT_DIR / "gitconfig"
    _write(config, text, 0o644)
    _include_last(config)


def _include_last(config: Path) -> None:
    """~/.gitconfig includes the console's settings once, at its very end, moved back there at
    each write: git reads a file in order, so what comes after the include wins over it. That
    keeps the hosts with rules on orca-git-credential alone, even after a later `gh auth
    setup-git` (whose own helper, left in place, serves the host again once it has no rule), and
    the rules' authors over a global [user] written later."""
    gitconfig = HOME / ".gitconfig"
    block = f"[include]\n\tpath = {config}\n"
    try:
        text = gitconfig.read_text()
        mode = stat.S_IMODE(gitconfig.stat().st_mode)
    except FileNotFoundError:
        text, mode = "", 0o644
    text = text.replace(block, "")
    text = "".join(ln for ln in text.splitlines(keepends=True) if ln.strip() != f"path = {config}")
    if text and not text.endswith("\n"):
        text += "\n"
    _write(gitconfig, text + block, mode)


# --- the CLIs ---------------------------------------------------------------------------

def cli_env() -> dict:
    env = {k: v for k, v in os.environ.items() if k not in TOKEN_ENV}
    env["PATH"] = f"{HOME / '.local' / 'bin'}:{env.get('PATH', '/usr/local/bin:/usr/bin:/bin')}"
    env.update(NO_COLOR="1", GH_PROMPT_DISABLED="1", GLAB_NO_PROMPT="1", BROWSER="true",
               GIT_TERMINAL_PROMPT="0")
    return env


def cli(*args: str, stdin: str = "", timeout: int = CLI_TIMEOUT) -> subprocess.CompletedProcess:
    try:
        return subprocess.run(list(args), capture_output=True, text=True, timeout=timeout,
                              input=stdin, env=cli_env())
    except FileNotFoundError:
        raise Refused(f"{args[0]} is not installed: install it below (Forge CLIs).")
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise Refused(f"{args[0]} did not answer: {exc}"[:300])


def _failure(proc: subprocess.CompletedProcess, what: str) -> Refused:
    lines = [ANSI_RE.sub("", ln).strip() for ln in (proc.stderr or "").splitlines()]
    detail = next((ln for ln in reversed(lines) if ln), f"exit code {proc.returncode}")
    return Refused(f"{what}: {detail}"[:300])


def gh_accounts(host: str) -> list[dict]:
    """gh's accounts on a host: [{login, active, state}]."""
    if not shutil.which("gh", path=cli_env()["PATH"]):
        return []
    proc = cli("gh", "auth", "status", "--hostname", host, "--json", "hosts")
    try:
        hosts = json.loads(proc.stdout or "{}").get("hosts") or {}
    except json.JSONDecodeError:
        return []
    return [{"login": a.get("login"), "active": bool(a.get("active")), "state": a.get("state")}
            for a in hosts.get(host) or [] if a.get("login")]


def glab_login(host: str) -> str | None:
    """The account glab holds on a host, if any (glab keeps one per host)."""
    if not shutil.which("glab", path=cli_env()["PATH"]):
        return None
    if not cli("glab", "config", "get", "token", "--host", host).stdout.strip():
        return None
    user = cli("glab", "config", "get", "user", "--host", host).stdout.strip()
    if not user:
        proc = cli("glab", "api", "--hostname", host, "user")
        try:
            user = json.loads(proc.stdout or "{}").get("username") or ""
        except json.JSONDecodeError:
            user = ""
    return user or "?"


class _Refuse(urllib.request.HTTPRedirectHandler):
    """urllib would send the token's header on to wherever a redirect points."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


_NO_REDIRECT = urllib.request.build_opener(_Refuse)


def forge_user(forge: str, host: str, token: str) -> str:
    """Who a token belongs to, from the forge's API (GitLab, Gitea, Forgejo)."""
    if forge == "gitlab":
        url, header = f"https://{host}/api/v4/user", ("PRIVATE-TOKEN", token)
    else:
        url, header = f"https://{host}/api/v1/user", ("Authorization", f"token {token}")
    req = urllib.request.Request(url, headers={header[0]: header[1], "Accept": "application/json"})
    try:
        with _NO_REDIRECT.open(req, timeout=20) as resp:
            body = json.loads(resp.read(1024 * 1024) or b"{}")
    except urllib.error.HTTPError as exc:
        if 300 <= exc.code < 400:
            raise Refused(f"{host} redirects its API (HTTP {exc.code}): give the host the API "
                          "answers on.")
        raise Refused(f"{host} refused the token (HTTP {exc.code}).")
    except (urllib.error.URLError, OSError, ValueError) as exc:
        raise Refused(f"{host} cannot be reached: {getattr(exc, 'reason', exc)}"[:300])
    login = body.get("username") if forge == "gitlab" else body.get("login")
    if not isinstance(login, str) or not LOGIN_RE.match(login):
        raise Refused(f"{host} did not say who the token belongs to.")
    return login


# --- accounts -----------------------------------------------------------------------------

def account_id(forge: str, host: str, login: str) -> str:
    raw = f"{forge}-{host}-{login}".lower()
    return re.sub(r"[^a-z0-9._-]+", "-", raw).strip("-.")[:100]


def check_host(forge: str, host: str) -> str:
    if forge not in FORGES:
        raise Refused("Unknown forge.")
    host = (host or FORGES[forge][1]).strip().lower()
    host = re.sub(r"^https://", "", host).rstrip("/")
    if host.endswith(":443"):
        host = host[:-4]
    if not HOST_RE.match(host):
        raise Refused("The host must be a name, with a port if any (gitlab.example.com).")
    if host in factory_forge_hosts():
        raise Refused("This is the factory's forge: its account comes from the secret store, "
                      "not from the console.")
    return host


def _check_token(token: str) -> str:
    token = (token or "").strip()
    if not token or len(token) > 1024 or not re.match(r"^[\x21-\x7e]+$", token):
        raise Refused("Invalid token.")
    return token


def _add(data: dict, account: dict) -> dict:
    data["accounts"] = [a for a in data["accounts"] if a.get("id") != account["id"]] + [account]
    save(data)
    return public_account(account)


def add_token(forge: str, host: str, token: str, bot: bool) -> dict:
    """An account from a pasted token. GitHub: gh holds it. GitLab: glab holds the first account
    of a host, the console the others. Gitea, Forgejo: the console, and tea when installed."""
    host = check_host(forge, host)
    token = _check_token(token)
    with LOCK:
        data = load()
        if forge == "github":
            before = gh_accounts(host)
            proc = cli("gh", "auth", "login", "--hostname", host, "--git-protocol", "https",
                       "--insecure-storage", "--with-token", stdin=token + "\n")
            if proc.returncode != 0:
                raise _failure(proc, "gh refused the token")
            login = _gh_new_login(host, before)
            account = {"forge": forge, "host": host, "login": login, "store": "gh"}
        elif forge == "gitlab":
            login = forge_user(forge, host, token)
            held = glab_login(host)
            if held is None:
                proc = cli("glab", "auth", "login", "--hostname", host, "--insecure-storage",
                           "--setup-git-credential-helper", "--stdin", stdin=token + "\n")
                if proc.returncode != 0:
                    raise _failure(proc, "glab refused the token")
                account = {"forge": forge, "host": host, "login": login, "store": "glab"}
            elif held == login:
                raise Refused(f"glab already holds {login} on {host}.")
            else:
                account = {"forge": forge, "host": host, "login": login, "store": "file"}
        else:
            login = forge_user(forge, host, token)
            account = {"forge": forge, "host": host, "login": login, "store": "file"}
        account["id"] = account_id(forge, host, login)
        account["bot"] = bool(bot)
        if account["store"] == "file":
            _store_token(account["id"], token)
            if forge in ("gitea", "forgejo"):
                account["tea"] = _tea_login_add(account["id"], host, token)
        return _add(data, account)


def _tea_login_add(name: str, host: str, token: str) -> bool:
    """tea signed in too, for the CLI itself (git uses the console's copy: tea's own helper picks
    the first login of a host, not an account). The token goes through the environment."""
    tea = tea_binary()
    if not tea:
        return False
    _tea_logout(tea, name)
    env = cli_env()
    env.update(GITEA_SERVER_URL=f"https://{host}", GITEA_SERVER_TOKEN=token)
    try:
        proc = subprocess.run([tea, "login", "add", "--name", name], capture_output=True, text=True,
                              timeout=CLI_TIMEOUT, env=env, stdin=subprocess.DEVNULL)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return proc.returncode == 0


def _tea_logout(tea: str, name: str) -> None:
    try:
        subprocess.run([tea, "logout", name], capture_output=True, timeout=CLI_TIMEOUT, env=cli_env(),
                       stdin=subprocess.DEVNULL)
    except (OSError, subprocess.TimeoutExpired):
        pass


def _gh_new_login(host: str, before: list[dict]) -> str:
    """The account gh just signed in (it becomes the active one). The previous active account,
    if any, is made active again: Orca's integration and the agents' gh use the active account,
    which stays the owner's rather than a bot's added later."""
    after = gh_accounts(host)
    active = next((a for a in after if a["active"]), None)
    if not active:
        raise Refused("gh signed in, but no account is active.")
    previous = next((a for a in before if a["active"]), None)
    if previous and previous["login"] != active["login"]:
        cli("gh", "auth", "switch", "--hostname", host, "--user", previous["login"])
    # git on that host, for the repositories no rule covers: gh's helper, with its active account
    # (the console's settings, included last, still win on a host with rules).
    cli("gh", "auth", "setup-git", "--hostname", host)
    return active["login"]


def remove_account(account_id_: str) -> dict:
    """Sign out of the CLI that holds it, delete the console's token, and drop its rules."""
    with LOCK:
        data = load()
        if not any(a.get("id") == account_id_ for a in data["accounts"]):
            adopt(account_id_)                  # an account gh held before this page
            data = load()
        account = next(a for a in data["accounts"] if a.get("id") == account_id_)
        store, host, login = account.get("store"), account.get("host"), account.get("login")
        if store == "gh":
            proc = cli("gh", "auth", "logout", "--hostname", host, "--user", login)
            if proc.returncode != 0 and any(a["login"] == login for a in gh_accounts(host)):
                raise _failure(proc, "gh could not sign out")
        elif store == "glab":
            proc = cli("glab", "auth", "logout", "--hostname", host)
            if proc.returncode != 0 and glab_login(host):
                raise _failure(proc, "glab could not sign out")
        elif store == "file":
            token_path(account["id"]).unlink(missing_ok=True)
            if account.get("tea") and tea_binary():
                _tea_logout(tea_binary(), account["id"])
        data["accounts"] = [a for a in data["accounts"] if a.get("id") != account_id_]
        data["rules"] = [r for r in data["rules"] if r.get("account") != account_id_]
        save(data)
        return {"ok": True}


def public_account(account: dict) -> dict:
    """What the browser sees: never a token."""
    return {k: account.get(k) for k in ("id", "forge", "host", "login", "bot", "store", "tea")}


def set_rule(prefix: str, account: str, author_name: str, author_email: str) -> dict:
    prefix = normalize_prefix(prefix)
    if urlsplit(prefix).netloc in factory_forge_hosts():
        raise Refused("This is the factory's forge: it keeps its own credentials.")
    author_name, author_email = (author_name or "").strip(), (author_email or "").strip()
    if author_name and not NAME_RE.match(author_name):
        raise Refused("Invalid author name.")
    if author_email and not EMAIL_RE.match(author_email):
        raise Refused("Invalid author email.")
    with LOCK:
        data = load()
        if not any(a.get("id") == account for a in data["accounts"]):
            adopt(account)                      # an account gh held before this page
            data = load()
        target = next(a for a in data["accounts"] if a.get("id") == account)
        if urlsplit(prefix).netloc != target.get("host"):
            raise Refused(f"{target.get('login')} is an account of {target.get('host')}, "
                          f"not of {urlsplit(prefix).netloc}.")
        rule = {"prefix": prefix + ("/" if urlsplit(prefix).path == "" else ""), "account": account}
        if author_name:
            rule["authorName"] = author_name
        if author_email:
            rule["authorEmail"] = author_email
        data["rules"] = [r for r in data["rules"] if normalize_any(r.get("prefix", "")) != prefix]
        data["rules"].append(rule)
        data["rules"].sort(key=lambda r: normalize_any(r["prefix"]))
        save(data)
        return {"ok": True}


def remove_rule(prefix: str) -> dict:
    with LOCK:
        data = load()
        key = normalize_any(prefix or "")
        kept = [r for r in data["rules"] if normalize_any(r.get("prefix", "")) != key]
        if len(kept) == len(data["rules"]):
            raise Refused("Unknown rule.")
        data["rules"] = kept
        save(data)
        return {"ok": True}


# --- device flows (GitHub, GitLab) -------------------------------------------------------

CODE_RE = re.compile(r"one-time code:\s*([A-Za-z0-9-]{4,16})")
URL_RE = re.compile(r"(https://[^\s]+)")


def parse_device_line(line: str) -> dict:
    """gh and glab print the same two lines:
         ! First copy your one-time code: ABCD-1234
         Open this URL to continue in your web browser: https://github.com/login/device
         Then open this URL on any device to authorize: https://gitlab.com/oauth/device
    """
    line = ANSI_RE.sub("", line).strip()
    found = {}
    m = CODE_RE.search(line)
    if m:
        found["code"] = m.group(1)
    m = URL_RE.search(line)
    if m and "open" in line.lower():
        found["url"] = m.group(1).rstrip(".,")
    return found


class DeviceFlow:
    """One sign-in at a time, with a link and a code: gh (`auth login --web`, BROWSER=true) or
    glab (`auth login --device`). The CLI prints the code and polls the forge until it is
    approved or expires; nothing to answer. The account is added when the CLI succeeds."""

    def __init__(self):
        self.lock = threading.Lock()
        self.proc: subprocess.Popen | None = None
        self.state: dict = {"status": "idle"}

    def snapshot(self) -> dict:
        with self.lock:
            return dict(self.state)

    def start(self, forge: str, host: str, bot: bool) -> dict:
        host = check_host(forge, host)
        if not FORGES[forge][3]:
            raise Refused(f"{FORGES[forge][0]} has no sign-in with a code here: paste a token.")
        with self.lock:
            if self.proc and self.proc.poll() is None:
                return dict(self.state)
        if forge == "github":
            before = gh_accounts(host) if shutil.which("gh", path=cli_env()["PATH"]) else []
            cmd = ["gh", "auth", "login", "--hostname", host, "--git-protocol", "https",
                   "--skip-ssh-key", "--web", "--insecure-storage"]
        else:
            before = []
            held = glab_login(host)
            if held:
                raise Refused(f"glab already holds {held} on {host} (one account per host): "
                              "add another account of this host with a token.")
            cmd = ["glab", "auth", "login", "--hostname", host, "--device", "--insecure-storage",
                   "--setup-git-credential-helper"]
        with self.lock:
            if self.proc and self.proc.poll() is None:
                return dict(self.state)
            try:
                self.proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                             stderr=subprocess.STDOUT, text=True, env=cli_env())
            except FileNotFoundError:
                raise Refused(f"{cmd[0]} is not installed: install it below (Forge CLIs).")
            except OSError as exc:
                raise Refused(f"Cannot run {cmd[0]}: {exc}")
            self.state = {"status": "starting", "forge": forge, "host": host,
                          "startedAt": time.time()}
            threading.Thread(target=self._watch, args=(self.proc, forge, host, bot, before),
                             daemon=True).start()
            return dict(self.state)

    def cancel(self) -> dict:
        with self.lock:
            if self.proc and self.proc.poll() is None:
                self.proc.terminate()
            self.state = {"status": "idle"}
            return dict(self.state)

    def _watch(self, proc, forge, host, bot, before) -> None:
        tail: list[str] = []
        found: dict = {}
        for line in proc.stdout:
            clean = ANSI_RE.sub("", line).strip()
            if not clean:
                continue
            tail = (tail + [clean])[-6:]
            found.update(parse_device_line(clean))
            if "code" in found and "url" in found:
                with self.lock:
                    if self.proc is proc and self.state.get("status") == "starting":
                        self.state = {"status": "waiting", "forge": forge, "host": host,
                                      "code": found["code"], "url": found["url"]}
        proc.stdout.close()
        code = proc.wait()
        with self.lock:
            if self.proc is not proc or self.state.get("status") == "idle":
                return                                          # cancelled or superseded
        result: dict
        if code != 0:
            result = {"status": "error", "error": " ".join(tail[-3:]) or f"{forge} failed (code {code})"}
        else:
            try:
                with LOCK:
                    if forge == "github":
                        login, store = _gh_new_login(host, before), "gh"
                    else:
                        login, store = glab_login(host) or "?", "glab"
                    account = {"forge": forge, "host": host, "login": login, "store": store,
                               "id": account_id(forge, host, login), "bot": bool(bot)}
                    _add(load(), account)
                result = {"status": "done", "login": login}
            except Refused as exc:
                result = {"status": "error", "error": str(exc)}
        with self.lock:
            if self.proc is proc and self.state.get("status") != "idle":
                self.state = result


DEVICE_FLOW = DeviceFlow()


# --- forge CLIs ------------------------------------------------------------------------------

def catalog() -> dict:
    try:
        return json.loads(CATALOG.read_text())
    except (OSError, json.JSONDecodeError):
        return {}


def arch() -> str:
    machine = platform.machine().lower()
    return {"x86_64": "amd64", "amd64": "amd64", "aarch64": "arm64", "arm64": "arm64"}.get(machine, machine)


def _expand(value: str, entry: dict) -> str:
    return value.replace("{version}", entry["version"]).replace("{arch}", arch())


def cli_path(entry: dict) -> Path:
    dest = entry["dest"]
    return HOME / dest[2:] if dest.startswith("~/") else Path(dest)


def tea_binary() -> str | None:
    """The tea the image's wrapper runs: the one installed in the home, else the image's."""
    entry = catalog().get("tea")
    for candidate in ([str(cli_path(entry))] if entry else []) + ["/opt/tea/tea"]:
        if os.access(candidate, os.X_OK):
            return candidate
    return None


_VERSION_RE = re.compile(r"\d+\.\d+\.\d+")
_VERSIONS: dict[tuple, str | None] = {}


def _version(path: Path) -> str | None:
    try:
        st = path.stat()
    except OSError:
        return None
    key = (str(path), st.st_size, st.st_mtime_ns)
    if key not in _VERSIONS:
        try:
            out = subprocess.run([str(path), "--version"], capture_output=True, text=True, timeout=10,
                                 stdin=subprocess.DEVNULL, env=cli_env()).stdout
            m = _VERSION_RE.search(ANSI_RE.sub("", out))
            _VERSIONS[key] = m.group(0) if m else None
        except (OSError, subprocess.TimeoutExpired):
            _VERSIONS[key] = None
    return _VERSIONS[key]


def clis_status() -> list[dict]:
    out = []
    for name, entry in catalog().items():
        path = cli_path(entry)
        installed = os.access(path, os.X_OK)
        image = entry.get("image")
        out.append({
            "name": name, "label": entry.get("label", name), "pinned": entry["version"],
            "path": str(path), "installed": installed,
            "version": _version(path) if installed else None,
            # The image's own copy, used while none is installed in the home.
            "image": image if image and os.access(image, os.X_OK) else None,
        })
    return out


def install_cli(name: str) -> dict:
    """Download the catalog's pinned version, check its SHA-256, then put it in place (atomic).
    A checksum mismatch installs nothing."""
    entry = catalog().get(name)
    if not entry:
        raise Refused("Unknown CLI.")
    expected = (entry.get("sha256") or {}).get(arch())
    if not expected or not re.fullmatch(r"[0-9a-f]{64}", expected):
        raise Refused(f"The catalog has no SHA-256 for {name} on {arch()}.")
    url = _expand(entry["url"], entry)
    dest = cli_path(entry)
    dest.parent.mkdir(parents=True, exist_ok=True)
    # Not under LOCK: a slow download must not hold the other actions back; os.replace is atomic.
    with tempfile.TemporaryDirectory(dir=dest.parent, prefix=f".{name}-") as tmp:
        download = Path(tmp) / "download"
        digest = hashlib.sha256()
        size = 0
        try:
            with urllib.request.urlopen(url, timeout=60) as resp, open(download, "wb") as f:
                while chunk := resp.read(1024 * 1024):
                    size += len(chunk)
                    if size > MAX_DOWNLOAD:
                        raise Refused(f"{name}: the download is larger than expected.")
                    digest.update(chunk)
                    f.write(chunk)
        except (urllib.error.URLError, OSError) as exc:
            raise Refused(f"{name}: download failed: {getattr(exc, 'reason', exc)}"[:300])
        if digest.hexdigest() != expected:
            raise Refused(f"{name} {entry['version']}: checksum mismatch (expected {expected}, "
                          f"got {digest.hexdigest()}): not installed.")
        binary = Path(tmp) / name
        member = entry.get("member")
        if member:
            member = _expand(member, entry)
            try:
                with tarfile.open(download) as tar:
                    info = tar.getmember(member)
                    if not info.isfile():
                        raise KeyError(member)
                    with tar.extractfile(info) as src, open(binary, "wb") as dst:
                        shutil.copyfileobj(src, dst)
            except (KeyError, tarfile.TarError) as exc:
                raise Refused(f"{name}: {member} is not in the archive ({exc}).")
        else:
            download.rename(binary)
        os.chmod(binary, 0o755)
        os.replace(binary, dest)
    _VERSIONS.clear()
    return {"ok": True, "version": entry["version"]}


def remove_cli(name: str) -> dict:
    entry = catalog().get(name)
    if not entry:
        raise Refused("Unknown CLI.")
    with LOCK:
        cli_path(entry).unlink(missing_ok=True)
    return {"ok": True}


# --- the page --------------------------------------------------------------------------------

def state() -> dict:
    try:
        data = load()
        error = None
    except Refused as exc:
        data, error = {"accounts": [], "rules": []}, str(exc)
    accounts = [public_account(a) for a in data["accounts"]]
    # gh's accounts signed in before this page (the former GitHub sign-in), listed too so that a
    # rule can use them.
    known = {(a["store"], a["host"], a["login"]) for a in accounts}
    try:
        for account in gh_accounts("github.com"):
            if ("gh", "github.com", account["login"]) not in known:
                accounts.append({"id": account_id("github", "github.com", account["login"]),
                                 "forge": "github", "host": "github.com", "login": account["login"],
                                 "bot": False, "store": "gh", "adopt": True})
    except Refused:
        pass
    return {
        "error": error,
        "accounts": accounts,
        "rules": data["rules"],
        "clis": clis_status(),
        "login": DEVICE_FLOW.snapshot(),
        "forges": {k: {"label": v[0], "host": v[1], "device": v[3]} for k, v in FORGES.items()},
        "factoryForge": sorted(factory_forge_hosts()),
        "envToken": sorted(k for k in ("GH_TOKEN", "GITHUB_TOKEN", "GITLAB_TOKEN") if os.environ.get(k)),
    }


def adopt(account_id_: str) -> dict:
    """Keep an account gh already holds (listed by state()) in the console's list."""
    with LOCK:
        data = load()
        if any(a.get("id") == account_id_ for a in data["accounts"]):
            return {"ok": True}
        for account in gh_accounts("github.com"):
            if account_id("github", "github.com", account["login"]) == account_id_:
                _add(data, {"id": account_id_, "forge": "github", "host": "github.com",
                            "login": account["login"], "bot": False, "store": "gh"})
                return {"ok": True}
    raise Refused("Unknown account.")
