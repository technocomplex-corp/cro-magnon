#!/usr/bin/env python3
"""A fake Forgejo API (under /api/v1) and a fake GitHub API (under /gh) for
test/technocomplex/forge-migrate.sh. Their Git repositories are bare repositories of the state
directory, reached by Git through file:// URLs; the fake APIs read and change them with git.

Usage: fake-forge-github.py STATE_DIR   (prints "Forwarding from 127.0.0.1:PORT -> 3000")

STATE_DIR holds forge/<org>/<repo>.git, github/<owner>/<repo>.git, github/<repo>.private (a file:
the repository is private), github/<repo>.issues (the number of its issues and pull requests,
0 when missing), github/<repo>.no-issues (its issues are turned off), forge-version (Forgejo's version, 15.0.14 when missing), and the files the fake
writes: forge-meta-<repo>.json,
mirrors-<repo>.json, rulesets-<repo>.json, protected-<repo> (written by the kubectl stub, as the
accounts' CronJob would), activity-<repo> (an issue changed on the forge), migrate-<repo>.json
(the import request, without its token), calls.log (every request: method and path).
"""

import base64
import datetime
import glob
import http.server
import json
import os
import subprocess
import sys
import urllib.parse

STATE = sys.argv[1]
ORG, OWNER = "example", "acme"
FORGE_AUTH = "Basic " + base64.b64encode(b"forge-admin:Admin-Password-0123456789").decode()
READ = "github_pat_11READREAD0123456789_readonlyreadonlyreadonlyreadonly012345"
MIRROR = "github_pat_11ABCDEFG0123456789_abcdefghijklmnopqrstuvwxyz0123456789"
ADMIN = "github_pat_11ADMINADM0123456789_adminadminadminadminadminadminadmin01"
# Forgejo before 16 reads GitHub's issue list 45 at a time and stops at the first page of fewer.
ISSUE_PAGE = 45


def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")


def git(*args, cwd=None):
    return subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True, check=False)


def load(name, default):
    path = os.path.join(STATE, name)
    if os.path.exists(path):
        with open(path) as f:
            return json.load(f)
    return default


def issue_count(repo):
    path = os.path.join(STATE, "github", repo + ".issues")
    if not os.path.exists(path):
        return 0
    with open(path) as f:
        return int(f.read().strip() or 0)


def forge_version():
    path = os.path.join(STATE, "forge-version")
    if not os.path.exists(path):
        return "15.0.14+gitea-1.22.0"
    with open(path) as f:
        return f.read().strip()


def save(name, value):
    with open(os.path.join(STATE, name), "w") as f:
        json.dump(value, f)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def answer(self, code, body=None):
        data = json.dumps(body).encode() if body is not None else b""
        self.send_response(code)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def body(self):
        length = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(length)) if length else {}

    def route(self):
        url = urllib.parse.urlparse(self.path)
        parts = url.path.strip("/").split("/")
        query = urllib.parse.parse_qs(url.query)
        with open(os.path.join(STATE, "calls.log"), "a") as f:
            f.write(f"{self.command} {url.path}\n")
        if parts[0] == "gh":
            return self.github(parts[1:], query)
        if parts[:2] == ["api", "v1"]:
            if self.headers.get("Authorization") != FORGE_AUTH:
                return self.answer(401, {"message": "unauthorized"})
            return self.forge(parts[2:], query)
        return self.answer(404)

    # --- Forgejo -------------------------------------------------------------------------------

    def forge(self, p, query):
        m = self.command
        if p == ["orgs", ORG] and m == "GET":
            return self.answer(200, {"username": ORG})
        if p == ["version"] and m == "GET":
            return self.answer(200, {"version": forge_version()})
        if p == ["repos", "migrate"] and m == "POST":
            body = self.body()
            if body.get("auth_token") != READ:
                return self.answer(422, {"message": "Authentication failed"})
            repo = body["repo_name"]
            path = os.path.join(STATE, "forge", ORG, repo + ".git")
            if os.path.exists(path):
                return self.answer(409, {"message": "already exists"})
            # Forgejo 15's bug: a full last page of issues, then the first page again; the failed
            # import is removed.
            items = issue_count(repo)
            if (body.get("issues") and items and items % ISSUE_PAGE == 0
                    and int(forge_version().split(".")[0]) < 16):
                return self.answer(500, {"message": "unique constraint violation: UNIQUE constraint "
                                                    "failed: issue.repo_id, issue.index"})
            out = git("clone", "--bare", "--quiet", body["clone_addr"], path)
            if out.returncode:
                return self.answer(500, {"message": out.stderr})
            save(f"forge-meta-{repo}.json", {"created_at": now()})
            body.pop("auth_token")
            save(f"migrate-{repo}.json", body)
            return self.answer(201, {"name": repo})
        if len(p) < 3 or p[:2] != ["repos", ORG]:
            return self.answer(404)
        repo = p[2]
        path = os.path.join(STATE, "forge", ORG, repo + ".git")
        if not os.path.exists(path):
            return self.answer(404, {"message": "not found"})
        rest = p[3:]
        if not rest and m == "GET":
            meta = load(f"forge-meta-{repo}.json", {})
            return self.answer(200, {"name": repo, "default_branch": "main", "empty": False,
                                     "created_at": meta.get("created_at"), "open_issues_count": 1,
                                     "open_pr_counter": 2})
        if not rest and m == "DELETE":
            subprocess.run(["rm", "-rf", path], check=True)
            for name in glob.glob(os.path.join(STATE, f"*-{repo}.json")) + [os.path.join(STATE, f"protected-{repo}")]:
                # The import's request and GitHub's rulesets are not the forge's.
                if os.path.exists(name) and not os.path.basename(name).startswith(("migrate-", "rulesets-")):
                    os.remove(name)
            return self.answer(204)
        if rest == ["push_mirrors"] and m == "GET":
            return self.answer(200, load(f"mirrors-{repo}.json", []))
        if rest == ["push_mirrors"] and m == "POST":
            body = self.body()
            if body.get("remote_password") != MIRROR:
                return self.answer(400, {"message": "wrong token"})
            mirrors = load(f"mirrors-{repo}.json", [])
            mirrors.append({"remote_name": f"remote_mirror_{len(mirrors)}", "remote_address": body["remote_address"],
                            "branch_filter": body.get("branch_filter", ""), "sync_on_commit": body["sync_on_commit"],
                            "interval": body["interval"], "last_update": "0001-01-01T00:00:00Z", "last_error": ""})
            save(f"mirrors-{repo}.json", mirrors)
            return self.answer(200, mirrors[-1])
        if len(rest) == 2 and rest[0] == "push_mirrors" and m == "DELETE":
            save(f"mirrors-{repo}.json", [x for x in load(f"mirrors-{repo}.json", []) if x["remote_name"] != rest[1]])
            return self.answer(204)
        if rest == ["push_mirrors-sync"] and m == "POST":
            mirrors = load(f"mirrors-{repo}.json", [])
            for mirror in mirrors:
                target = mirror["remote_address"]
                # GitHub refuses a push to a branch whose ruleset requires status checks.
                gh_repo = target.rstrip("/").split("/")[-1].removesuffix(".git")
                if any(r.get("type") == "required_status_checks"
                       for rs in load(f"rulesets-{gh_repo}.json", []) for r in rs.get("rules", [])):
                    mirror["last_error"] = "refused by a ruleset: required status checks"
                    mirror["last_update"] = now()
                    continue
                out = git("push", "--quiet", "--force", "--prune", target, "+refs/heads/*:refs/heads/*",
                          "+refs/tags/*:refs/tags/*", cwd=path)
                mirror["last_error"] = out.stderr if out.returncode else ""
                mirror["last_update"] = now()
            save(f"mirrors-{repo}.json", mirrors)
            return self.answer(200)
        if len(rest) == 3 and rest[:2] == ["git", "commits"] and m == "GET":
            ok = git("cat-file", "-e", rest[2] + "^{commit}", cwd=path).returncode == 0
            return self.answer(200, {"sha": rest[2]}) if ok else self.answer(404)
        if rest == ["branch_protections"] and m == "GET":
            if os.path.exists(os.path.join(STATE, f"protected-{repo}")):
                return self.answer(200, [{"rule_name": "main"}, {"rule_name": "[!bcdfprst]**"}])
            return self.answer(200, [])
        if rest[:1] == ["contents"] and m == "GET":
            directory = "/".join(rest[1:])
            out = git("ls-tree", "--name-only", f"main:{directory}", cwd=path)
            if out.returncode:
                return self.answer(404)
            return self.answer(200, [{"name": n} for n in out.stdout.split()])
        if rest == ["issues"] and m == "GET":
            if os.path.exists(os.path.join(STATE, f"activity-{repo}")):
                return self.answer(200, [{"number": 7, "updated_at": now()}])
            return self.answer(200, [])
        return self.answer(404)

    # --- GitHub --------------------------------------------------------------------------------

    def github(self, p, query):
        m = self.command
        auth = self.headers.get("Authorization", "")
        token = auth.removeprefix("Bearer ")
        if token not in (READ, ADMIN):
            return self.answer(401, {"message": "Bad credentials"})
        if len(p) < 3 or p[:2] != ["repos", OWNER]:
            return self.answer(404)
        repo = p[2]
        path = os.path.join(STATE, "github", OWNER, repo + ".git")
        if not os.path.exists(path):
            return self.answer(404, {"message": "Not Found"})
        private = os.path.exists(os.path.join(STATE, "github", repo + ".private"))
        no_issues = os.path.exists(os.path.join(STATE, "github", repo + ".no-issues"))
        rest = p[3:]
        if not rest and m == "GET":
            return self.answer(200, {"name": repo, "private": private, "default_branch": "main",
                                     "archived": False, "has_issues": not no_issues,
                                     "owner": {"login": OWNER, "type": "Organization"}})
        if rest == ["issues"] and m == "GET":
            if no_issues:
                return self.answer(410, {"message": "Issues are disabled for this repo"})
            # Issues and pull requests together, as GitHub lists them.
            page, per_page = int(query.get("page", ["1"])[0]), int(query.get("per_page", ["30"])[0])
            numbers = list(range(1, issue_count(repo) + 1))[(page - 1) * per_page:page * per_page]
            return self.answer(200, [{"number": n} for n in numbers])
        if len(rest) == 2 and rest[0] == "commits" and m == "GET":
            ok = git("cat-file", "-e", rest[1] + "^{commit}", cwd=path).returncode == 0
            return self.answer(200, {"sha": rest[1]}) if ok else self.answer(422, {"message": "No commit found"})
        if rest[:1] == ["rulesets"]:
            rulesets = load(f"rulesets-{repo}.json", [])
            if m != "GET" and token != ADMIN:
                return self.answer(403, {"message": "Resource not accessible by personal access token"})
            if len(rest) == 1 and m == "GET":
                return self.answer(200, [{"id": r["id"], "name": r["name"]} for r in rulesets])
            if len(rest) == 1 and m == "POST":
                body = self.body()
                body["id"] = max([r["id"] for r in rulesets] + [100]) + 1
                rulesets.append(body)
                save(f"rulesets-{repo}.json", rulesets)
                return self.answer(201, body)
            rid = int(rest[1])
            found = [r for r in rulesets if r["id"] == rid]
            if not found:
                return self.answer(404)
            if m == "GET":
                return self.answer(200, found[0])
            if m == "PUT":
                body = self.body()
                body["id"] = rid
                save(f"rulesets-{repo}.json", [body if r["id"] == rid else r for r in rulesets])
                return self.answer(200, body)
            if m == "DELETE":
                save(f"rulesets-{repo}.json", [r for r in rulesets if r["id"] != rid])
                return self.answer(204)
        return self.answer(404)

    do_GET = do_POST = do_PUT = do_DELETE = route


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(f"Forwarding from 127.0.0.1:{server.server_port} -> 3000", flush=True)
server.serve_forever()
