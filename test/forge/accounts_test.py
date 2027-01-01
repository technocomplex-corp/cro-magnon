#!/usr/bin/env python3
"""Permission tests of the forge's accounts and protections (docs/forge.md#tests).

Runs against a throwaway Forgejo that has only its local admin (test/forge/accounts.sh starts
one in a container): never against a real forge, whose protections and tokens it changes.

1. charts/forge-config/scripts/forge_config.py applies CONFIG.json (rendered from the chart's
   values); the admin, as the owner, creates two repositories; two more runs protect them, and
   the last one changes nothing;
2. scripts/forge/forge-tokens.py issues every account's token, and the local admin's token of the
   runner's KEDA scaler, which reads the organization's CI queue and nothing else;
3. each account does what the product specification allows and is refused the rest
   (product-spec.md#forge, forge identities), through Git over HTTP and the API;
4. the owner's approval and the required checks gate the merges;
5. a change made by hand is undone by the next run, and a new repository is not writable by an
   agent until it is protected.

Usage: accounts_test.py CONFIG.json, with FORGE_URL, FORGEJO_ADMIN_USERNAME and
FORGEJO_ADMIN_PASSWORD. Requires git.
"""

import base64
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
RECONCILER = os.path.join(ROOT, "charts/forge-config/scripts/forge_config.py")
TOKENS = os.path.join(ROOT, "scripts/forge/forge-tokens.py")

URL = os.environ["FORGE_URL"].rstrip("/")
ADMIN = os.environ["FORGEJO_ADMIN_USERNAME"]
ADMIN_PASSWORD = os.environ["FORGEJO_ADMIN_PASSWORD"]

results = []


def check(account, action, ok, detail=""):
    results.append((ok, account, action, detail))
    print(f"{'PASS' if ok else 'FAIL'}  {account:<9} {action}{'' if ok else ': ' + detail}", flush=True)


class Client:
    def __init__(self, name, token=None):
        self.name = name
        if token:
            self.auth = f"token {token}"
            self.secret = token
        else:
            self.auth = "Basic " + base64.b64encode(f"{ADMIN}:{ADMIN_PASSWORD}".encode()).decode()
            self.secret = ADMIN_PASSWORD

    def api(self, method, path, body=None):
        """Returns (HTTP status, decoded body or None)."""
        data = None if body is None else json.dumps(body).encode()
        request = urllib.request.Request(f"{URL}/api/v1{path}", data=data, method=method)
        request.add_header("Authorization", self.auth)
        if data is not None:
            request.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                raw = response.read()
                return response.status, (json.loads(raw) if raw else None)
        except urllib.error.HTTPError as e:
            raw = e.read()
            try:
                return e.code, json.loads(raw)
            except ValueError:
                return e.code, raw.decode(errors="replace")

    def raw(self, method, path, data=None, basic=False):
        """A request outside /api/v1 (the package registries): returns (HTTP status, start of the
        body). With `basic`, the token as a Basic password, as `docker login` sends it."""
        request = urllib.request.Request(f"{URL}{path}", data=data, method=method)
        if data is not None:
            request.add_header("Content-Type", "application/octet-stream")
        auth = self.auth
        if basic:
            auth = "Basic " + base64.b64encode(f"{self.name}:{self.secret}".encode()).decode()
        request.add_header("Authorization", auth)
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                return response.status, response.read()[:200].decode(errors="replace")
        except urllib.error.HTTPError as e:
            return e.code, e.read()[:200].decode(errors="replace")

    def remote(self, repo):
        host = urllib.parse.urlsplit(URL)
        user = ADMIN if self.name == "owner" else self.name
        return f"{host.scheme}://{user}:{self.secret}@{host.netloc}/{repo}.git"


def git(cwd, *args):
    result = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True,
                            env=dict(os.environ, GIT_TERMINAL_PROMPT="0"))
    return result.returncode, (result.stdout + result.stderr).strip()


def push(client, work, repo, *refspecs):
    code, out = git(work, "push", client.remote(repo), *refspecs)
    return code == 0, out.splitlines()[-1] if out else ""


def reconcile(config, *extra):
    result = subprocess.run([sys.executable, RECONCILER, config, *extra], capture_output=True, text=True,
                            env=dict(os.environ, FORGEJO_URL=URL))
    print(result.stdout + result.stderr, end="", flush=True)
    if result.returncode != 0:
        sys.exit("forge_config.py failed")
    changed = re.search(r"(?:changed|would change) (\d+) items", result.stdout)
    return int(changed.group(1)) if changed else -1


def main(config_path):
    with open(config_path, encoding="utf-8") as f:
        config = json.load(f)
    org = config["organization"]["name"]
    accounts = config["accounts"]
    names = {role: a["username"] for role, a in accounts.items()}
    # The owner works with a token too: Forgejo hashes the password of every request made with
    # it, about a second each.
    status, token = Client("owner").api("POST", f"/users/{ADMIN}/tokens", {
        "name": "accounts-test", "scopes": ["write:admin", "write:organization", "write:repository",
                                            "write:user", "write:issue"]})
    assert status == 201, f"cannot create the owner's token: {status}"
    owner = Client("owner", token["sha1"])
    app, other = f"{org}/app", f"{org}/site"

    print("==> Reconcile, create the repositories, reconcile again")
    reconcile(config_path)
    for name in ("app", "site"):
        status, _ = owner.api("POST", f"/orgs/{org}/repos", {
            "name": name, "private": True, "auto_init": True, "default_branch": "main"})
        assert status == 201, f"cannot create {org}/{name}: {status}"
    reconcile(config_path)
    check("forge-config", "a second run changes nothing", reconcile(config_path) == 0)
    check("forge-config", "a dry run changes nothing", reconcile(config_path, "--dry-run") == 0)

    print("==> Tokens")
    tokens_dir = tempfile.mkdtemp()
    roles = [f"{role}={user}" for role, user in names.items()]
    result = subprocess.run([sys.executable, TOKENS, "--url", URL, "--out", tokens_dir, *roles],
                            capture_output=True, text=True)
    print(result.stdout + result.stderr, end="")
    assert result.returncode == 0, "forge-tokens.py failed"
    clients = {}
    for role, user in names.items():
        with open(os.path.join(tokens_dir, role), encoding="utf-8") as f:
            token = f.read()
        check(role, "token printed nowhere", token not in result.stdout + result.stderr)
        clients[role] = Client(user, token)
    dev, ops, renovate, release, argocd, registry = (
        clients[r] for r in ("dev", "ops", "renovate", "release", "argocd", "registry"))

    work = tempfile.mkdtemp()
    code, out = git(work, "clone", "-q", owner.remote(app), ".")
    assert code == 0, out
    git(work, "config", "user.email", "test@example.com")
    git(work, "config", "user.name", "test")

    def commit(message):
        git(work, "commit", "-q", "--allow-empty", "-m", message)
        return git(work, "rev-parse", "HEAD")[1]

    print("==> Owner")
    commit("owner")
    check("owner", "push main", push(owner, work, app, "HEAD:refs/heads/main")[0])
    git(work, "tag", "v0.1.0")
    check("owner", "push tag v0.1.0", push(owner, work, app, "refs/tags/v0.1.0")[0])
    check("owner", "push branch chore/1-x", push(owner, work, app, "HEAD:refs/heads/chore/1-x")[0])

    print("==> Dev")
    base = commit("dev")
    for branch in ("feat/1-a", "fix/2-b", "tune/3-c", "docs/5-e", "chore/6-f", "refactor/7-g", "revert/8-h"):
        check("dev", f"push {branch}", push(dev, work, app, f"HEAD:refs/heads/{branch}")[0])
    git(work, "commit", "-q", "--amend", "--allow-empty", "-m", "dev amended")
    check("dev", "force-push its branch", push(dev, work, app, "+HEAD:refs/heads/feat/1-a")[0])
    check("dev", "delete its branch", push(dev, work, app, ":refs/heads/tune/3-c")[0])
    git(work, "reset", "-q", "--hard", base)
    for branch in ("main", "misc/4-d", "feature", "feat", "release/1.0", "re/9", "refactoring/10", "docs"):
        ok, out = push(dev, work, app, f"HEAD:refs/heads/{branch}")
        check("dev", f"push {branch} refused", not ok, out)
    for tag in ("v9.9.9", "x-1"):
        git(work, "tag", "-f", tag)
        ok, out = push(dev, work, app, f"refs/tags/{tag}")
        check("dev", f"push tag {tag} refused", not ok, out)
    status, _ = dev.api("POST", f"/repos/{app}/tags", {"tag_name": "v8.0.0", "target": "main"})
    check("dev", "create a tag through the API refused", status >= 400, str(status))
    status, _ = dev.api("POST", f"/repos/{app}/releases", {"tag_name": "v7.0.0", "target_commitish": "main", "name": "x"})
    check("dev", "create a release refused", status >= 400, str(status))
    status, pr = dev.api("POST", f"/repos/{app}/pulls", {"head": "feat/1-a", "base": "main", "title": "feat: a"})
    check("dev", "open a pull request", status == 201, str(status))
    pr_number = pr["number"] if status == 201 else 0
    status, _ = dev.api("POST", f"/repos/{app}/pulls/{pr_number}/merge", {"Do": "squash"})
    check("dev", "merge its pull request refused", status >= 400, str(status))
    status, issue = dev.api("POST", f"/repos/{app}/issues", {"title": "dev issue"})
    check("dev", "open an issue", status == 201, str(status))
    issue_number = issue["number"] if status == 201 else 0
    status, _ = dev.api("POST", f"/user/repos", {"name": "own"})
    check("dev", "create a repository refused", status >= 400, str(status))
    status, _ = dev.api("POST", f"/orgs/{org}/repos", {"name": "own"})
    check("dev", "create an organization repository refused", status >= 400, str(status))
    status, _ = dev.api("POST", f"/repos/{app}/forks", {})
    check("dev", "fork refused", status >= 400, str(status))
    status, _ = dev.api("PATCH", f"/repos/{app}/branch_protections/main", {"enable_push": False})
    check("dev", "change a protection refused", status >= 400, str(status))
    # The runs and job logs of Actions (Forgejo 16 and later), docs/forge.md#job-logs-through-the-api.
    status, _ = dev.api("GET", f"/repos/{app}/actions/runs")
    check("dev", "list the Actions runs", status == 200, str(status))

    print("==> Ops")
    git(work, "reset", "-q", "--hard", base)
    code, _ = git(tempfile.mkdtemp(), "clone", "-q", ops.remote(app), ".")
    check("ops", "read the code", code == 0)
    for branch in ("feat/5-e", "fix/5-e", "ops/x"):
        ok, out = push(ops, work, app, f"HEAD:refs/heads/{branch}")
        check("ops", f"push {branch} refused", not ok, out)
    ok, out = push(ops, work, app, "refs/tags/x-1")
    check("ops", "push a tag refused", not ok, out)
    status, _ = ops.api("POST", f"/repos/{app}/issues", {"title": "ops finding"})
    check("ops", "open an issue", status == 201, str(status))
    status, _ = ops.api("POST", f"/repos/{app}/issues/{issue_number}/comments", {"body": "verdict"})
    check("ops", "comment on an issue", status == 201, str(status))
    status, _ = ops.api("GET", f"/repos/{app}/pulls")
    check("ops", "see the pull requests refused", status >= 400, str(status))
    status, _ = ops.api("POST", f"/repos/{app}/issues/{pr_number}/comments", {"body": "lgtm"})
    check("ops", "comment on a pull request refused", status >= 400, str(status))
    status, _ = ops.api("POST", f"/repos/{app}/pulls/{pr_number}/reviews", {"event": "APPROVED", "body": "ok"})
    check("ops", "approve a pull request refused", status >= 400, str(status))
    status, _ = ops.api("POST", f"/repos/{app}/pulls", {"head": "fix/2-b", "base": "main", "title": "fix: b"})
    check("ops", "open a pull request refused", status >= 400, str(status))
    status, _ = ops.api("POST", f"/repos/{app}/forks", {})
    check("ops", "fork refused", status >= 400, str(status))
    status, _ = ops.api("GET", f"/repos/{app}/actions/runs")
    check("ops", "list the Actions runs refused (no Actions unit)", status >= 400, str(status))

    print("==> Renovate")
    check("renovate", "push renovate/x", push(renovate, work, app, "HEAD:refs/heads/renovate/x")[0])
    commit("renovate rebase")
    check("renovate", "force-push its branch", push(renovate, work, app, "+HEAD:refs/heads/renovate/x")[0])
    git(work, "reset", "-q", "--hard", base)
    for branch in ("main", "deps/x"):
        ok, out = push(renovate, work, app, f"HEAD:refs/heads/{branch}")
        check("renovate", f"push {branch} refused", not ok, out)
    ok, out = push(renovate, work, app, "refs/tags/v9.9.9")
    check("renovate", "push a tag refused", not ok, out)
    status, rpr = renovate.api("POST", f"/repos/{app}/pulls", {"head": "renovate/x", "base": "main", "title": "chore(deps): x"})
    check("renovate", "open a pull request", status == 201, str(status))
    status, _ = renovate.api("POST", f"/repos/{app}/pulls/{rpr['number'] if rpr else 0}/merge", {"Do": "squash"})
    check("renovate", "merge refused", status >= 400, str(status))
    status, _ = renovate.api("POST", f"/repos/{app}/issues", {"title": "Dependency Dashboard"})
    check("renovate", "open its dashboard issue", status == 201, str(status))

    print("==> Release")
    git(work, "fetch", "-q", owner.remote(app), "main")
    git(work, "reset", "-q", "--hard", "FETCH_HEAD")
    commit("chore(release): 0.2.0")
    check("release", "push the release commit to main", push(release, work, app, "HEAD:refs/heads/main")[0])
    git(work, "tag", "v0.2.0")
    check("release", "push tag v0.2.0", push(release, work, app, "refs/tags/v0.2.0")[0])
    git(work, "tag", "other-1")
    ok, out = push(release, work, app, "refs/tags/other-1")
    check("release", "push tag other-1 refused", not ok, out)

    print("==> Argo CD")
    code, _ = git(tempfile.mkdtemp(), "clone", "-q", argocd.remote(other), ".")
    check("argocd", "read the code", code == 0)
    ok, out = push(argocd, work, other, "HEAD:refs/heads/feat/1-x")
    check("argocd", "push refused", not ok, out)
    status, _ = argocd.api("POST", f"/repos/{other}/issues", {"title": "x"})
    check("argocd", "open an issue refused", status >= 400, str(status))

    print("==> The forge's MCP server (forge-mcp): reads, never writes")
    mcp = clients["forge-mcp"]
    for path in (f"/repos/{app}", f"/repos/{app}/issues", f"/repos/{app}/issues/{issue_number}/comments",
                 f"/repos/{app}/pulls", f"/repos/{app}/pulls/{pr_number}/files", f"/repos/{app}/actions/runs",
                 f"/repos/{app}/contents/README.md", f"/repos/{other}/releases", "/user"):
        status, _ = mcp.api("GET", path)
        check("forge-mcp", f"read {path}", status == 200, str(status))
    code, _ = git(tempfile.mkdtemp(), "clone", "-q", mcp.remote(other), ".")
    check("forge-mcp", "read the code", code == 0)
    ok, out = push(mcp, work, other, "HEAD:refs/heads/feat/1-mcp")
    check("forge-mcp", "push refused", not ok, out)
    for method, path, body in (
            ("POST", f"/repos/{app}/issues", {"title": "x"}),
            ("POST", f"/repos/{app}/issues/{issue_number}/comments", {"body": "x"}),
            ("PATCH", f"/repos/{app}/issues/{issue_number}", {"state": "closed"}),
            ("POST", f"/repos/{app}/pulls/{pr_number}/reviews", {"event": "APPROVED", "body": "ok"}),
            ("POST", f"/repos/{app}/pulls/{pr_number}/merge", {"Do": "squash"}),
            ("POST", f"/repos/{app}/labels", {"name": "x", "color": "#000000"}),
            ("POST", f"/repos/{app}/forks", {}),
            ("POST", f"/repos/{app}/releases", {"tag_name": "v0.0.1-mcp"}),
            ("PUT", f"/repos/{app}/actions/secrets/X", {"data": "x"}),
            ("DELETE", f"/repos/{app}", None)):
        status, _ = mcp.api(method, path, body)
        check("forge-mcp", f"{method} {path} refused", status >= 400, str(status))
    # The forge MCP server's smoke test (test/forge/accounts.sh) runs it with this token.
    if os.environ.get("FORGE_MCP_TOKEN_FILE"):
        with open(os.environ["FORGE_MCP_TOKEN_FILE"], "w", encoding="utf-8") as f:
            f.write(mcp.secret)
    print("==> Registry: release publishes, registry pulls and nothing else")
    package = f"/api/packages/{org}/generic/tool/1.0.0/tool.txt"
    status, body = release.raw("PUT", package, b"tool")
    check("release", "publish a package of the organization", status == 201, f"{status} {body}")
    status, body = registry.raw("GET", package)
    check("registry", "read a package of the organization", status == 200, f"{status} {body}")
    status, body = registry.raw("PUT", f"/api/packages/{org}/generic/tool/1.0.1/tool.txt", b"x")
    check("registry", "publish refused", status >= 400, f"{status} {body}")
    status, body = dev.raw("PUT", f"/api/packages/{org}/generic/tool/1.0.2/tool.txt", b"x")
    check("dev", "publish a package refused", status >= 400, f"{status} {body}")
    # docker login: the registry's token endpoint, with the token as a Basic password.
    status, body = registry.raw("GET", "/v2/token", basic=True)
    check("registry", "log in to the container registry", status == 200, f"{status} {body}")
    code, _ = git(tempfile.mkdtemp(), "clone", "-q", registry.remote(app), ".")
    check("registry", "read the code refused", code != 0)
    status, _ = registry.api("GET", f"/repos/{app}/issues")
    check("registry", "read the issues refused", status >= 400, str(status))

    print("==> Merging: the owner's approval and the required checks")

    def merge(number):
        """Forgejo checks whether a pull request can merge after each push, in the background, and
        answers "Please try again later" meanwhile."""
        for _ in range(60):
            status, out = owner.api("POST", f"/repos/{app}/pulls/{number}/merge", {"Do": "squash"})
            if "try again later" not in str(out):
                return status, out
            time.sleep(1)
        return status, out

    def wait_for(number, head, stale_approval):
        """Until the pull request has its new head, and the owner's approval is marked stale."""
        for _ in range(60):
            _, pull = owner.api("GET", f"/repos/{app}/pulls/{number}")
            _, reviews = owner.api("GET", f"/repos/{app}/pulls/{number}/reviews")
            stale = any(r.get("state") == "APPROVED" and (r.get("stale") or r.get("dismissed"))
                        for r in reviews or [])
            if pull["head"]["sha"] == head and stale == stale_approval:
                return True
            time.sleep(1)
        return False

    def pass_checks(sha):
        for context in config["requiredChecks"]["contexts"]:
            name = context.replace("*", "") or "check"
            owner.api("POST", f"/repos/{app}/statuses/{sha}", {"state": "success", "context": f"ci / {name} (pull_request)"})

    status, out = merge(pr_number)
    check("owner", "merge without approval nor checks refused", status >= 400, f"{status} {out}")
    pass_checks(rpr["head"]["sha"])
    status, _ = dev.api("POST", f"/repos/{app}/pulls/{rpr['number']}/reviews", {"event": "APPROVED", "body": "ok"})
    check("dev", "approve a Renovate pull request", status == 200, str(status))
    status, out = merge(rpr["number"])
    check("dev", "its approval does not count for the merge", status >= 400 and "approv" in str(out).lower(), f"{status} {out}")
    owner.api("POST", f"/repos/{app}/pulls/{pr_number}/reviews", {"event": "APPROVED", "body": "ok"})
    status, out = merge(pr_number)
    check("owner", "merge with approval, without checks refused", status >= 400 and "status check" in str(out), f"{status} {out}")
    git(work, "fetch", "-q", owner.remote(app), "feat/1-a")
    git(work, "reset", "-q", "--hard", "FETCH_HEAD")
    with open(os.path.join(work, "change.txt"), "w") as f:
        f.write("change\n")
    git(work, "add", "change.txt")
    git(work, "commit", "-q", "-m", "feat: a change after the approval")
    push(dev, work, app, "HEAD:refs/heads/feat/1-a")
    head = git(work, "rev-parse", "HEAD")[1]
    pass_checks(head)
    check("owner", "a push after the approval makes it stale", wait_for(pr_number, head, True))
    status, out = merge(pr_number)
    check("owner", "a stale approval does not count", status >= 400 and "approv" in str(out).lower(), f"{status} {out}")
    owner.api("POST", f"/repos/{app}/pulls/{pr_number}/reviews", {"event": "APPROVED", "body": "ok"})
    wait_for(pr_number, head, True)
    status, out = merge(pr_number)
    check("owner", "merge with approval and checks", status == 200, f"{status} {out}")

    def on_top_of(repo, branch="main"):
        """A new commit on top of the branch, so that a refused push is refused by a protection or
        a permission, never because it is not a fast-forward."""
        code, out = git(work, "fetch", "-q", owner.remote(repo), branch)
        assert code == 0, out
        git(work, "reset", "-q", "--hard", "FETCH_HEAD")
        return commit(f"on top of {repo} {branch}")

    print("==> A change by hand is undone")
    owner.api("PATCH", f"/admin/users/{names['dev']}", {"login_name": names["dev"], "source_id": 0, "admin": True})
    owner.api("POST", f"/repos/{app}/branch_protections", {"rule_name": "extra/**"})
    owner.api("PATCH", f"/repos/{app}/branch_protections/main", {"push_whitelist_usernames": [ADMIN, names["dev"]]})
    _, teams = owner.api("GET", f"/orgs/{org}/teams")
    owners_team = next(t for t in teams if t["name"] == "Owners")
    owner.api("PUT", f"/teams/{owners_team['id']}/members/{names['dev']}")
    owner.api("POST", "/admin/users", {"username": "someone", "email": "someone@example.com",
                                       "password": "Someone-0123456789", "must_change_password": False})
    owner.api("PUT", f"/teams/{owners_team['id']}/members/someone")
    _, tags = owner.api("GET", f"/repos/{app}/tag_protections")
    for tag in tags:
        owner.api("DELETE", f"/repos/{app}/tag_protections/{tag['id']}")
    check("forge-config", "a run repairs what was changed by hand", reconcile(config_path) > 0)
    _, user = owner.api("GET", f"/users/{names['dev']}")
    check("forge-config", "dev is no admin again", user.get("is_admin") is False)
    _, members = owner.api("GET", f"/teams/{owners_team['id']}/members")
    logins = sorted(m["login"] for m in members)
    check("forge-config", "the Owners team holds the owners only", logins == [ADMIN], str(logins))
    on_top_of(app)
    ok, out = push(dev, work, app, "HEAD:refs/heads/main")
    check("dev", "push main refused after the repair", not ok, out)
    git(work, "tag", "-f", "v6.0.0")
    ok, out = push(dev, work, app, "refs/tags/v6.0.0")
    check("dev", "push a tag refused after the repair", not ok, out)
    check("owner", "the same push of main is a fast-forward", push(owner, work, app, "HEAD:refs/heads/main")[0])
    check("forge-config", "the next run changes nothing", reconcile(config_path) == 0)

    print("==> The owner blocks an account")
    owner.api("PATCH", f"/admin/users/{names['ops']}", {"login_name": names["ops"], "source_id": 0, "prohibit_login": True})
    reconcile(config_path)
    status, _ = ops.api("GET", f"/repos/{app}")
    check("ops", "stays blocked after a run", status in (401, 403), str(status))
    owner.api("PATCH", f"/admin/users/{names['ops']}", {"login_name": names["ops"], "source_id": 0, "prohibit_login": False})

    print("==> An archived repository")
    owner.api("PATCH", f"/repos/{other}", {"archived": True})
    reconcile(config_path)
    code, _ = git(tempfile.mkdtemp(), "clone", "-q", dev.remote(other), ".")
    check("dev", "still reads an archived repository", code == 0)
    owner.api("PATCH", f"/repos/{other}", {"archived": False})
    reconcile(config_path)

    print("==> A new repository")
    status, _ = owner.api("POST", f"/orgs/{org}/repos", {"name": "new", "private": True, "auto_init": True, "default_branch": "main"})
    assert status == 201
    new_repo = f"{org}/new"
    on_top_of(new_repo)
    ok, out = push(dev, work, new_repo, "HEAD:refs/heads/feat/1-n")
    check("dev", "no access to a new repository before the run", not ok, out)
    reconcile(config_path)
    ok, out = push(dev, work, new_repo, "HEAD:refs/heads/main")
    check("dev", "push main of the new repository refused", not ok, out)
    check("dev", "push feat/ of the new repository", push(dev, work, new_repo, "HEAD:refs/heads/feat/1-n")[0])
    check("owner", "push main of the new repository", push(owner, work, new_repo, "HEAD:refs/heads/main")[0])
    status, _ = argocd.api("GET", f"/repos/{new_repo}")
    check("argocd", "reads the new repository", status == 200, str(status))

    print("==> An account named like the admin is refused")
    with open(config_path, encoding="utf-8") as f:
        bad = json.load(f)
    bad["accounts"]["release"]["username"] = ADMIN
    bad_path = os.path.join(tempfile.mkdtemp(), "bad.json")
    with open(bad_path, "w", encoding="utf-8") as f:
        json.dump(bad, f)
    result = subprocess.run([sys.executable, RECONCILER, bad_path], capture_output=True, text=True,
                            env=dict(os.environ, FORGEJO_URL=URL))
    _, user = owner.api("GET", f"/users/{ADMIN}")
    check("forge-config", "refuses to manage the admin as an account",
          result.returncode != 0 and user.get("is_admin") is True, result.stderr.strip())

    print("==> Tokens again")
    result = subprocess.run([sys.executable, TOKENS, "--url", URL, "--out", tokens_dir, f"dev={names['dev']}"],
                            capture_output=True, text=True)
    status, _ = dev.api("GET", "/user")
    check("dev", "a new token replaces the old one", result.returncode == 0 and status == 401, str(status))
    result = subprocess.run([sys.executable, TOKENS, "--url", URL, "--out", tokens_dir, f"dev={ADMIN}"],
                            capture_output=True, text=True)
    check("forge-tokens", "no token for an admin", result.returncode != 0)

    print("==> The runner scaler's token (KEDA)")
    result = subprocess.run([sys.executable, TOKENS, "--url", URL, "--out", tokens_dir, "runner-scaler"],
                            capture_output=True, text=True)
    print(result.stdout + result.stderr, end="")
    assert result.returncode == 0, "forge-tokens.py runner-scaler failed"
    with open(os.path.join(tokens_dir, "runner-scaler"), encoding="utf-8") as f:
        token = f.read()
    scaler = Client(ADMIN, token)
    check("scaler", "token printed nowhere", token not in result.stdout + result.stderr)
    # What KEDA's forgejo-runner scaler reads (charts/forgejo-runner, mode keda).
    status, jobs = scaler.api("GET", f"/orgs/{org}/actions/runners/jobs?labels=docker,host")
    check("scaler", "reads the organization's CI queue", status == 200 and (jobs is None or isinstance(jobs, list)), str(status))
    status, _ = scaler.api("GET", f"/repos/{app}")
    check("scaler", "cannot read a repository", status in (403, 404), str(status))
    status, _ = scaler.api("POST", f"/orgs/{org}/labels", {"name": "scaler", "color": "#000000"})
    check("scaler", "cannot change the organization", status in (401, 403), str(status))
    status, _ = scaler.api("GET", "/admin/users")
    check("scaler", "cannot read the admin API", status in (401, 403), str(status))
    result = subprocess.run([sys.executable, TOKENS, "--url", URL, "--out", tokens_dir, f"runner-scaler={names['dev']}"],
                            capture_output=True, text=True)
    check("forge-tokens", "the scaler's token is the admin's only", result.returncode != 0)

    failed = [r for r in results if not r[0]]
    print(f"\n{len(results) - len(failed)} passed, {len(failed)} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: accounts_test.py CONFIG.json")
    sys.exit(main(sys.argv[1]))
