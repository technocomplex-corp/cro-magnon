"""Git accounts: orca-git-credential, the rules, git's configuration, the catalog, the device flows.

Stdlib only, no cluster and no network: fake gh and glab, a local HTTP server that records the
credentials git sends, and file:// downloads for the catalog. No real token anywhere: every token
here is a made-up `fake-...` value.
"""
from __future__ import annotations

import base64
import hashlib
import io
import json
import os
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import unittest
from contextlib import redirect_stderr
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
CONSOLE = HERE.parent
HELPER = CONSOLE / "orca-git-credential"
sys.path.insert(0, str(CONSOLE))

import gitaccounts  # noqa: E402

FAKE_GH = r'''#!/bin/sh
# gh auth token --hostname H --user U ; gh auth status --hostname H --json hosts
echo "gh $*" >> "$FAKE_CALLS"
case "$1 $2" in
  "auth token")
    if [ -n "$GH_TOKEN" ]; then echo "GH_TOKEN leaked into the helper" >&2; exit 3; fi
    case "$6" in
      alice) echo "fake-token-alice" ;;
      *) echo "no oauth token found for $4 account $6" >&2; exit 1 ;;
    esac ;;
  "auth status") cat "$FAKE_GH_STATUS" 2>/dev/null || echo '{"hosts":{}}' ;;
  "auth login")
    echo "! First copy your one-time code: ABCD-1234"
    echo "Open this URL to continue in your web browser: https://github.com/login/device"
    sleep 0.3
    printf '{"hosts":{"github.com":[{"login":"octo-bot","active":true,"state":"success"},{"login":"alice","active":false,"state":"success"}]}}' > "$FAKE_GH_STATUS" ;;
  "auth switch") printf '{"hosts":{"github.com":[{"login":"octo-bot","active":false,"state":"success"},{"login":"alice","active":true,"state":"success"}]}}' > "$FAKE_GH_STATUS" ;;
esac
'''

FAKE_GLAB = r'''#!/bin/sh
echo "glab $*" >> "$FAKE_CALLS"
if [ "$1 $2 $3" = "auth git-credential get" ]; then
  host=""
  while IFS= read -r line && [ -n "$line" ]; do
    case "$line" in host=*) host="${line#host=}" ;; esac
  done
  [ "$host" = gitlab.example.com ] || exit 1
  printf 'capability[]=authtype\npassword=fake-token-gitlab\nusername=glab\n'
fi
'''


def executable(path: Path, body: str) -> Path:
    path.write_text(body)
    path.chmod(0o755)
    return path


class Sandbox(unittest.TestCase):
    """A home, fake CLIs first on the PATH, and the console's module pointed at them."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name) / "home"
        self.bin = Path(self.tmp.name) / "bin"
        self.bin.mkdir(parents=True)
        self.home.mkdir()
        executable(self.bin / "gh", FAKE_GH)
        executable(self.bin / "glab", FAKE_GLAB)
        self.calls = Path(self.tmp.name) / "calls"
        self.git_dir = self.home / ".config" / "orca-git"
        env = {"HOME": str(self.home), "PATH": f"{self.bin}:{os.environ['PATH']}",
               "FAKE_CALLS": str(self.calls), "FAKE_GH_STATUS": str(Path(self.tmp.name) / "gh-status"),
               "ORCA_GIT_DIR": str(self.git_dir), "ORCA_FORGE_RUN_DIR": str(Path(self.tmp.name) / "run"),
               "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0"}
        for key in ("GH_TOKEN", "GITHUB_TOKEN", "GITLAB_TOKEN", "ORCA_GITEA_API_BASE_URL",
                    "GIT_CONFIG_COUNT", "ORCA_FORGE_HOST", "XDG_CONFIG_HOME"):
            os.environ.pop(key, None)
        self.env = mock.patch.dict(os.environ, env)
        self.env.start()
        self.addCleanup(self.env.stop)
        self.addCleanup(self.tmp.cleanup)
        for name, value in (("HOME", self.home), ("GIT_DIR", self.git_dir), ("HELPER", str(HELPER)),
                            ("FORGE_RUN_DIR", Path(self.tmp.name) / "run")):
            patcher = mock.patch.object(gitaccounts, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def write_rules(self, accounts, rules):
        self.git_dir.mkdir(parents=True, exist_ok=True)
        (self.git_dir / "accounts.json").write_text(json.dumps({"accounts": accounts, "rules": rules}))

    def token_file(self, account_id, token, mode=0o600):
        path = self.git_dir / "tokens" / account_id
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(token + "\n")
        path.chmod(mode)

    def helper(self, request: str, *, action="get", env=None):
        proc = subprocess.run([sys.executable, str(HELPER), action], input=request, text=True,
                              capture_output=True, timeout=30, env={**os.environ, **(env or {})})
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout, proc.stderr


ACCOUNTS = [
    {"id": "github-alice", "forge": "github", "host": "github.com", "login": "alice", "store": "gh"},
    {"id": "github-bot", "forge": "github", "host": "github.com", "login": "acme-bot", "store": "file",
     "bot": True},
    {"id": "gitlab-team", "forge": "gitlab", "host": "gitlab.example.com", "login": "team", "store": "glab"},
    {"id": "github-ghost", "forge": "github", "host": "github.com", "login": "ghost", "store": "gh"},
]
RULES = [
    {"prefix": "https://github.com/", "account": "github-alice"},
    {"prefix": "https://github.com/acme-bots/", "account": "github-bot"},
    {"prefix": "https://github.com/acme-bots/private", "account": "github-ghost"},
    {"prefix": "https://gitlab.example.com/", "account": "gitlab-team"},
]


def request(host, path=None, protocol="https"):
    lines = [f"protocol={protocol}", f"host={host}"] + ([f"path={path}"] if path is not None else [])
    return "\n".join(lines) + "\n\n"


class HelperTests(Sandbox):
    def setUp(self):
        super().setUp()
        self.write_rules(ACCOUNTS, RULES)
        self.token_file("github-bot", "fake-token-bot")

    def test_longest_prefix_wins(self):
        out, _ = self.helper(request("github.com", "octo/repo.git"))
        self.assertEqual(out, "username=alice\npassword=fake-token-alice\n")
        # A bot's organization inside the human's host.
        out, _ = self.helper(request("github.com", "acme-bots/tool.git"))
        self.assertEqual(out, "username=acme-bot\npassword=fake-token-bot\n")
        # On a path boundary only: acme-bots-two is not acme-bots.
        out, _ = self.helper(request("github.com", "acme-bots-two/tool.git"))
        self.assertEqual(out, "username=alice\npassword=fake-token-alice\n")

    def test_case_does_not_matter(self):
        out, _ = self.helper(request("github.com", "Acme-Bots/Tool.git"))
        self.assertEqual(out, "username=acme-bot\npassword=fake-token-bot\n")

    def test_glab_account(self):
        out, _ = self.helper(request("gitlab.example.com", "team/repo.git"))
        self.assertEqual(out, "username=glab\npassword=fake-token-gitlab\n")

    def test_unknown_host_passes_through(self):
        out, err = self.helper(request("forge.example.org", "a/b.git"))
        self.assertEqual((out, err), ("", ""))
        self.assertFalse(self.calls.exists())           # no CLI asked

    def test_no_token_stops_git(self):
        # The rule's account has no token: git must not fall back to another account.
        out, err = self.helper(request("github.com", "acme-bots/private.git"))
        self.assertEqual(out, "quit=1\n")
        self.assertIn("github-ghost", err)
        self.assertNotIn("fake-token", err)

    def test_environment_tokens_are_not_passed_to_the_cli(self):
        out, _ = self.helper(request("github.com", "octo/repo"), env={"GH_TOKEN": "fake-token-env"})
        self.assertEqual(out, "username=alice\npassword=fake-token-alice\n")

    def test_path_required_for_deeper_rules(self):
        out, err = self.helper(request("github.com"))
        self.assertEqual(out, "quit=1\n")
        self.assertIn("useHttpPath", err)
        # A host with a host-wide rule only does not need it.
        out, _ = self.helper(request("gitlab.example.com"))
        self.assertIn("password=fake-token-gitlab", out)

    def test_token_file_readable_by_others_is_refused(self):
        self.token_file("github-bot", "fake-token-bot", mode=0o644)
        out, err = self.helper(request("github.com", "acme-bots/tool.git"))
        self.assertEqual(out, "quit=1\n")
        self.assertNotIn("fake-token", err)

    def test_factory_forge_is_never_answered(self):
        self.write_rules(ACCOUNTS + [{"id": "forge", "forge": "forgejo", "host": "forge.example.com",
                                      "login": "x", "store": "file"}],
                         RULES + [{"prefix": "https://forge.example.com/", "account": "forge"}])
        self.token_file("forge", "fake-token-forge")
        out, _ = self.helper(request("forge.example.com", "a/b.git"))
        self.assertIn("fake-token-forge", out)          # without a factory forge, a rule like another
        for env in ({"ORCA_GITEA_API_BASE_URL": "https://forge.example.com/api/v1"},
                    {"GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "url.http://forgejo-http:3000/.insteadof",
                     "GIT_CONFIG_VALUE_0": "https://forge.example.com"}):
            with self.subTest(env):
                self.assertEqual(self.helper(request("forge.example.com", "a/b.git"), env=env)[0], "")
        run = Path(os.environ["ORCA_FORGE_RUN_DIR"])
        run.mkdir()
        (run / "url").write_text("https://forge.example.com\n")
        self.assertEqual(self.helper(request("forge.example.com", "a/b.git"))[0], "")

    def test_store_and_erase_do_nothing(self):
        for action in ("store", "erase"):
            out, err = self.helper(request("github.com", "octo/repo") + "username=u\npassword=p\n",
                                   action=action)
            self.assertEqual((out, err), ("", ""))
        self.assertFalse(self.calls.exists())

    def test_no_rules_file(self):
        (self.git_dir / "accounts.json").unlink()
        self.assertEqual(self.helper(request("github.com", "octo/repo")), ("", ""))


class RecordingServer(BaseHTTPRequestHandler):
    """A git server that only asks for credentials, and records the ones it gets."""
    seen: list = []

    def do_GET(self):
        auth = self.headers.get("Authorization")
        if not auth:
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="test"')
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        user, _, password = base64.b64decode(auth.split()[1]).decode().partition(":")
        RecordingServer.seen.append((self.path.split("/info/refs")[0], user, password))
        self.send_response(403)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args):
        pass


class GitEndToEndTests(Sandbox):
    """git itself, with the configuration the console writes, against a local HTTP server."""

    def setUp(self):
        super().setUp()
        RecordingServer.seen = []
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), RecordingServer)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.base = f"http://127.0.0.1:{self.server.server_address[1]}"
        # gh's own `setup-git`, left by an earlier sign-in: the console's settings come after it.
        (self.home / ".gitconfig").write_text(
            f'[credential "{self.base}"]\n\thelper =\n\thelper = !gh auth git-credential\n')
        self.accounts = [
            {"id": "human", "forge": "gitea", "host": "127.0.0.1", "login": "human", "store": "file"},
            {"id": "bot", "forge": "gitea", "host": "127.0.0.1", "login": "bot", "store": "file", "bot": True},
        ]
        self.token_file("human", "fake-token-human")
        self.token_file("bot", "fake-token-bot")
        gitaccounts.save({"accounts": self.accounts, "rules": [
            {"prefix": f"{self.base}/", "account": "human", "authorName": "Human",
             "authorEmail": "human@example.com"},
            {"prefix": f"{self.base}/bots/", "account": "bot", "authorName": "Acme Bot",
             "authorEmail": "bot@example.com"},
        ]})

    def git(self, *args, cwd=None):
        return subprocess.run(["git", *args], capture_output=True, text=True, timeout=60,
                              cwd=cwd, stdin=subprocess.DEVNULL)

    def test_credentials_per_prefix(self):
        for path in ("team/app.git", "bots/tool.git", "bots-not/x.git"):
            self.git("ls-remote", f"{self.base}/{path}")
        self.assertEqual(RecordingServer.seen, [
            ("/team/app.git", "human", "fake-token-human"),
            ("/bots/tool.git", "bot", "fake-token-bot"),
            ("/bots-not/x.git", "human", "fake-token-human"),
        ])
        # The include is there once, and last, even after something appended to ~/.gitconfig.
        with open(self.home / ".gitconfig", "a") as f:
            f.write('[user]\n\tname = Global\n[credential "%s"]\n\thelper =\n' % self.base)
        gitaccounts.save(gitaccounts.load())
        includes = self.git("config", "--global", "--get-all", "include.path").stdout.split()
        self.assertEqual(includes, [str(self.git_dir / "gitconfig")])
        self.assertTrue((self.home / ".gitconfig").read_text().endswith(
            f"[include]\n\tpath = {self.git_dir / 'gitconfig'}\n"))
        self.git("ls-remote", f"{self.base}/bots/tool.git")
        self.assertEqual(RecordingServer.seen[-1], ("/bots/tool.git", "bot", "fake-token-bot"))

    def test_without_rules_the_hosts_own_helper_answers(self):
        # A helper of the user's own (gh's setup-git, say) for that host, before the rules.
        (self.home / ".gitconfig").write_text(
            f'[credential "{self.base}"]\n\thelper =\n'
            '\thelper = "!f() { echo username=gh-user; echo password=fake-token-gh; }; f"\n')
        gitaccounts.save(gitaccounts.load())
        self.git("ls-remote", f"{self.base}/team/app.git")
        gitaccounts.remove_rule(f"{self.base}/bots/")
        gitaccounts.remove_rule(f"{self.base}/")
        self.git("ls-remote", f"{self.base}/team/app.git")
        self.assertEqual(RecordingServer.seen, [("/team/app.git", "human", "fake-token-human"),
                                                ("/team/app.git", "gh-user", "fake-token-gh")])

    def test_author_per_prefix(self):
        for remote, name in ((f"{self.base}/team/app.git", "Human"), (f"{self.base}/bots/tool", "Acme Bot"),
                             (f"{self.base}/bots/tool.git", "Acme Bot"), ("https://elsewhere.example/x", "")):
            with self.subTest(remote):
                repo = Path(self.tmp.name) / f"repo{abs(hash(remote))}"
                self.git("init", "-q", str(repo))
                self.git("remote", "add", "origin", remote, cwd=repo)
                self.assertEqual(self.git("config", "user.name", cwd=repo).stdout.strip(), name)

    def test_removing_a_rule_rewrites_the_configuration(self):
        gitaccounts.remove_rule(f"{self.base}/bots")
        self.git("ls-remote", f"{self.base}/bots/tool.git")
        self.assertEqual(RecordingServer.seen, [("/bots/tool.git", "human", "fake-token-human")])
        self.assertEqual(len(list((self.git_dir / "authors").glob("*.gitconfig"))), 1)


class RulesTests(Sandbox):
    def test_prefixes(self):
        ok = {
            "https://github.com": "https://github.com",
            "https://GitHub.com/": "https://github.com",
            "https://github.com/acme/": "https://github.com/acme",
            "https://gitlab.example.com:443/team/repo.git": "https://gitlab.example.com/team/repo",
            "https://forge.example.com:8443/a": "https://forge.example.com:8443/a",
        }
        for given, expected in ok.items():
            with self.subTest(given):
                self.assertEqual(gitaccounts.normalize_prefix(given), expected)
        for bad in ("http://github.com/", "github.com/acme", "https://github.com/a b",
                    'https://github.com/a"]\n[core', "https://github.com/../x", "https://u:p@github.com/",
                    "https://github.com/a?x=1", ""):
            with self.subTest(bad):
                with self.assertRaises(gitaccounts.Refused):
                    gitaccounts.normalize_prefix(bad)

    def test_rules(self):
        self.write_rules([ACCOUNTS[0]], [])
        gitaccounts.set_rule("https://github.com/acme/", "github-alice", "Alice", "alice@example.com")
        gitaccounts.set_rule("https://github.com/acme", "github-alice", "", "")   # replaces it
        data = gitaccounts.load()
        self.assertEqual(data["rules"], [{"prefix": "https://github.com/acme", "account": "github-alice"}])
        for args in (("https://gitlab.com/x/", "github-alice"), ("https://github.com/x/", "nobody"),
                     ("https://github.com/x/", "github-alice", "A\nB"),
                     ("https://github.com/x/", "github-alice", "", "not an email")):
            with self.subTest(args):
                args = args + ("",) * (4 - len(args))
                with self.assertRaises(gitaccounts.Refused):
                    gitaccounts.set_rule(*args)
        with mock.patch.dict(os.environ, {"ORCA_GITEA_API_BASE_URL": "https://github.com/api/v1"}):
            with self.assertRaises(gitaccounts.Refused):
                gitaccounts.set_rule("https://github.com/y/", "github-alice", "", "")
        gitaccounts.remove_rule("https://github.com/acme/")
        self.assertEqual(gitaccounts.load()["rules"], [])

    def test_gitconfig_rendering(self):
        text, authors = gitaccounts.render_gitconfig({"rules": [
            {"prefix": "https://github.com/acme/", "account": "a", "authorName": 'A "q" \\', "authorEmail": "a@x.example"},
            {"prefix": "https://github.com/", "account": "b", "authorName": "B"},
        ]}, helper="/usr/local/bin/orca-git-credential", git_dir=Path("/h/.config/orca-git"))
        self.assertEqual(text.count('[credential "https://github.com"]'), 1)
        self.assertIn("\thelper =\n\thelper = /usr/local/bin/orca-git-credential\n\tuseHttpPath = true\n", text)
        # The longest prefix is included last, so its author wins.
        self.assertLess(text.index("remote.*.url:https://github.com/**"),
                        text.index("remote.*.url:https://github.com/acme/**"))
        self.assertIn('\tname = "A \\"q\\" \\\\"\n', "".join(authors.values()))

    def test_factory_forge_account_refused(self):
        with mock.patch.dict(os.environ, {"ORCA_FORGE_HOST": "forge.example.com"}):
            with self.assertRaises(gitaccounts.Refused):
                gitaccounts.add_token("forgejo", "forge.example.com", "fake-token", False)


class TokenAccountTests(Sandbox):
    def test_gitea_token_kept_private(self):
        with mock.patch.object(gitaccounts, "forge_user", return_value="dev-bot") as who:
            out = gitaccounts.add_token("gitea", "gitea.example.com", " fake-token-gitea ", True)
        who.assert_called_once_with("gitea", "gitea.example.com", "fake-token-gitea")
        self.assertEqual(out["id"], "gitea-gitea.example.com-dev-bot")
        path = self.git_dir / "tokens" / out["id"]
        self.assertEqual(path.read_text(), "fake-token-gitea\n")
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE((self.git_dir / "tokens").stat().st_mode), 0o700)
        self.assertNotIn("fake-token", json.dumps(gitaccounts.state()))
        self.assertNotIn("fake-token", (self.git_dir / "accounts.json").read_text())
        gitaccounts.set_rule("https://gitea.example.com/", out["id"], "", "")
        gitaccounts.remove_account(out["id"])
        self.assertFalse(path.exists())
        self.assertEqual(gitaccounts.load(), {"version": 1, "accounts": [], "rules": []})

    def test_token_not_sent_on_a_redirect(self):
        seen = []

        class Redirecting(BaseHTTPRequestHandler):
            def do_GET(self):
                seen.append((self.path, self.headers.get("Authorization")))
                self.send_response(302)
                self.send_header("Location", "/elsewhere")
                self.send_header("Content-Length", "0")
                self.end_headers()

            def log_message(self, *args):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Redirecting)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        real = gitaccounts.urllib.request.Request

        def plain_http(url, **kw):
            return real(url.replace("https://", "http://"), **kw)
        with mock.patch.object(gitaccounts.urllib.request, "Request", plain_http):
            with self.assertRaisesRegex(gitaccounts.Refused, "redirects"):
                gitaccounts.forge_user("gitea", f"127.0.0.1:{server.server_address[1]}", "fake-token-r")
        self.assertEqual(seen, [("/api/v1/user", "token fake-token-r")])

    def test_bad_tokens(self):
        for token in ("", "a b", "x" * 2000, "é"):
            with self.subTest(token):
                with self.assertRaises(gitaccounts.Refused):
                    gitaccounts.add_token("gitea", "gitea.example.com", token, False)


class DeviceFlowTests(Sandbox):
    def test_parse_gh_and_glab(self):
        lines = {
            "! First copy your one-time code: ABCD-1234": {"code": "ABCD-1234"},
            "\x1b[0;33m!\x1b[0m First copy your one-time code: \x1b[0;1;39mABCD-1234\x1b[0m": {"code": "ABCD-1234"},
            "Open this URL to continue in your web browser: https://github.com/login/device":
                {"url": "https://github.com/login/device"},
            "First copy your one-time code: WXYZ9876": {"code": "WXYZ9876"},
            "Then open this URL on any device to authorize: https://gitlab.example.com/oauth/device":
                {"url": "https://gitlab.example.com/oauth/device"},
            "- Signing into gitlab.com": {},
            "Waiting for authorization...": {},
        }
        for line, expected in lines.items():
            with self.subTest(line):
                self.assertEqual(gitaccounts.parse_device_line(line), expected)

    def test_github_sign_in_keeps_the_active_account(self):
        Path(os.environ["FAKE_GH_STATUS"]).write_text(
            '{"hosts":{"github.com":[{"login":"alice","active":true,"state":"success"}]}}')
        flow = gitaccounts.DeviceFlow()
        self.assertEqual(flow.start("github", "", True)["status"], "starting")
        deadline = time.time() + 10
        seen_code = False
        while time.time() < deadline and flow.snapshot()["status"] in ("starting", "waiting"):
            seen_code = seen_code or flow.snapshot().get("code") == "ABCD-1234"
            time.sleep(0.02)
        self.assertEqual(flow.snapshot(), {"status": "done", "login": "octo-bot"})
        self.assertTrue(seen_code)
        self.assertIn("gh auth switch --hostname github.com --user alice", self.calls.read_text())
        account = gitaccounts.load()["accounts"][0]
        self.assertEqual((account["login"], account["store"], account["bot"]), ("octo-bot", "gh", True))

    def test_glab_one_account_per_host(self):
        with mock.patch.object(gitaccounts, "glab_login", return_value="team"):
            with self.assertRaises(gitaccounts.Refused):
                gitaccounts.DeviceFlow().start("gitlab", "gitlab.example.com", False)
        with self.assertRaises(gitaccounts.Refused):
            gitaccounts.DeviceFlow().start("gitea", "gitea.example.com", False)


class CatalogTests(Sandbox):
    def setUp(self):
        super().setUp()
        payload = b"#!/bin/sh\necho 'gh version 9.8.7 (test)'\n"
        self.archive = Path(self.tmp.name) / "gh_9.8.7_linux_amd64.tar.gz"
        with tarfile.open(self.archive, "w:gz") as tar:
            info = tarfile.TarInfo("gh_9.8.7_linux_amd64/bin/gh")
            info.size = len(payload)
            info.mode = 0o755
            tar.addfile(info, io.BytesIO(payload))
        self.sha = hashlib.sha256(self.archive.read_bytes()).hexdigest()
        self.catalog = Path(self.tmp.name) / "catalog.json"
        patcher = mock.patch.object(gitaccounts, "CATALOG", self.catalog)
        patcher.start()
        self.addCleanup(patcher.stop)
        arch = mock.patch.object(gitaccounts, "arch", return_value="amd64")
        arch.start()
        self.addCleanup(arch.stop)

    def write_catalog(self, sha):
        self.catalog.write_text(json.dumps({"gh": {
            "version": "9.8.7", "url": f"file://{self.tmp.name}/gh_{{version}}_linux_{{arch}}.tar.gz",
            "member": "gh_{version}_linux_{arch}/bin/gh", "sha256": {"amd64": sha},
            "dest": "~/.local/bin/gh"}}))

    def test_install_checks_the_checksum(self):
        self.write_catalog(self.sha)
        self.assertEqual(gitaccounts.install_cli("gh"), {"ok": True, "version": "9.8.7"})
        dest = self.home / ".local" / "bin" / "gh"
        self.assertTrue(os.access(dest, os.X_OK))
        self.assertEqual(gitaccounts.clis_status()[0]["version"], "9.8.7")
        gitaccounts.remove_cli("gh")
        self.assertFalse(dest.exists())

    def test_wrong_checksum_installs_nothing(self):
        self.write_catalog("0" * 64)
        with self.assertRaisesRegex(gitaccounts.Refused, "checksum mismatch"):
            gitaccounts.install_cli("gh")
        bindir = self.home / ".local" / "bin"
        self.assertEqual(list(bindir.iterdir()), [])     # nothing, not even a temporary file

    def test_missing_checksum_refused(self):
        self.write_catalog("")
        with self.assertRaises(gitaccounts.Refused):
            gitaccounts.install_cli("gh")

    def test_image_catalog(self):
        data = json.loads((CONSOLE / "forge-clis.json").read_text())
        self.assertEqual(set(data), {"gh", "glab", "tea"})
        for name, entry in data.items():
            with self.subTest(name):
                self.assertRegex(entry["version"], r"^\d+\.\d+\.\d+$")
                self.assertTrue(entry["url"].startswith("https://"))
                for arch in ("amd64", "arm64"):
                    self.assertRegex(entry["sha256"][arch], r"^[0-9a-f]{64}$")
        # The image's tea wrapper runs the tea installed there.
        wrapper = (CONSOLE.parent / "docker" / "tea").read_text()
        self.assertIn(data["tea"]["dest"].replace("~", "${HOME}"), wrapper)


class HttpLogTests(Sandbox):
    """A token sent to the console never reaches its log."""

    def test_token_not_logged(self):
        import app
        err = io.StringIO()
        with mock.patch.object(gitaccounts, "forge_user", return_value="dev"), redirect_stderr(err):
            out = app.GIT_ACTIONS["/api/git/token"][0](
                {"forge": "forgejo", "host": "forgejo.example.com", "token": "fake-token-secret"})
            app.log(app.GIT_ACTIONS["/api/git/token"][1](
                {"forge": "forgejo", "host": "forgejo.example.com", "token": "fake-token-secret"}))
        self.assertEqual(out["account"]["login"], "dev")
        self.assertNotIn("fake-token-secret", err.getvalue() + json.dumps(out))


if __name__ == "__main__":
    unittest.main()
