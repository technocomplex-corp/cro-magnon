#!/usr/bin/env python3
"""Move one repository from GitHub to the forge, and make its GitHub repository the mirror.

Step 9 of the migration to the three layers (docs/forge.md#repositories-move). It is generic: the
instance's own command, `technocomplex forge migrate`, runs it once per repository, in order, with
the owner's tokens, and prints the summary from what it reports.

Usage: forge-migrate.py [OPTIONS] COMMAND REPO

Commands:
  migrate REPO        imports REPO from GitHub with Forgejo's migration (code, issues, pull
                      requests, labels, milestones, releases) into the organization, then sets up
                      its push mirror to GitHub: every branch and tag, whether the GitHub repository
                      is public or private. A repository already on the forge is not touched (exit
                      4), unless --resync: then it is imported again when the forge copy has
                      nothing of its own (no branch head unknown to GitHub, no issue or pull request
                      activity since the import), else kept as it is; the mirror is set up again
                      in both cases. Refused before any change when Forgejo's import would fail
                      on GitHub's issue list (GITHUB_ISSUE_PAGE below).
  check-ruleset REPO  whether migrate will have to write the GitHub ruleset of the mirror, which it
                      does before the push mirror exists: exit 3 when it must be written (with the
                      admin token), 0 when it is in place, none applies, or the repository has
                      moved already (without --resync).
  apply-ruleset REPO  writes the ruleset with the admin token: only the mirror identity pushes.
  check REPO          reads the state on the forge: branch protections, CI workflows, mirror.

Options:
  --forge-url URL         Forgejo's base URL (through kubectl port-forward), http://127.0.0.1:PORT
  --org NAME              the forge's organization
  --github-owner NAME     the GitHub organization or user of the mirrors
  --github-api URL        default https://api.github.com (the tests use a fake one)
  --github-url URL        default https://github.com
  --forge-git-url URL     where Git reaches the forge's repositories (default: --forge-url)
  --rulesets-on-private   the GitHub plan enforces rulesets on private repositories (GitHub Free
                          does not: there the mirror token is the only write access)
  --resync                with migrate, see above
  --dry-run               says what would be done; changes nothing
  --result FILE           a JSON object, merged with what this run found, for the summary

Environment: FORGEJO_ADMIN_USERNAME, FORGEJO_ADMIN_PASSWORD (the forge's local admin, an owner);
GITHUB_READ_TOKEN (read the GitHub repository: migration, comparisons), GITHUB_MIRROR_TOKEN (the
push mirror), GITHUB_ADMIN_TOKEN (apply-ruleset only). No token value is ever printed or passed on
a command line: Git reads them from its environment.
"""

import argparse
import base64
import datetime
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$")
RULESET_NAMES = {
    "branch": "Mirror: only the mirror identity pushes branches",
    "tag": "Mirror: only the mirror identity pushes tags",
}
PUSH_MIRROR_INTERVAL = "1h0m0s"
# Forgejo's GitHub migration before 16.0 reads GitHub's issue list (issues and pull requests
# together) 45 at a time (999 SQL parameters / the 22 columns of its issue table), and stops at the
# first page of fewer: with a non-zero multiple of 45, its last page is full and it reads the first
# one again, whose issues then fail as duplicates ("UNIQUE constraint failed: issue.repo_id,
# issue.index"). Fixed in Forgejo 16.0 only: https://codeberg.org/forgejo/forgejo/pulls/13331
GITHUB_ISSUE_PAGE, ISSUE_PAGE_FIXED_IN = 45, 16
EXIT_FAILED, EXIT_RULESET, EXIT_ALREADY = 1, 3, 4


class Fail(Exception):
    pass


def log(message):
    print(message, flush=True)


class Api:
    """A JSON API with one Authorization header. 404 answers None."""

    def __init__(self, base, auth, name, dry_run=False):
        self.base, self.auth, self.name, self.dry_run = base.rstrip("/"), auth, name, dry_run

    def call(self, method, path, body=None, timeout=120, ok404=True):
        if method != "GET" and self.dry_run:
            log(f"  (dry run) {method} {self.name} {path.split('?')[0]}")
            return {}
        data = None if body is None else json.dumps(body).encode()
        request = urllib.request.Request(self.base + path, data=data, method=method)
        if self.auth:
            request.add_header("Authorization", self.auth)
        request.add_header("Accept", "application/json")
        request.add_header("User-Agent", "technocomplex-forge-migrate")
        if data is not None:
            request.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                raw = response.read()
                return json.loads(raw) if raw else {}
        except urllib.error.HTTPError as e:
            if e.code == 404 and ok404:
                return None
            # Neither API puts a token value in its error messages.
            detail = e.read().decode(errors="replace")[:300]
            raise Fail(f"{self.name}: {method} {path.split('?')[0]}: HTTP {e.code}: {detail}") from None
        except urllib.error.URLError as e:
            raise Fail(f"{self.name}: {method} {path.split('?')[0]}: {e.reason}") from None

    def get(self, path, **kw):
        return self.call("GET", path, **kw)

    def pages(self, path, limit_name="limit"):
        """Every item of a paginated list (Forgejo: page/limit; GitHub: page/per_page)."""
        items, page = [], 1
        sep = "&" if "?" in path else "?"
        while True:
            batch = self.get(f"{path}{sep}page={page}&{limit_name}=50") or []
            items.extend(batch)
            if len(batch) < 50:
                return items
            page += 1


def basic(user, password):
    return "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()


def ls_remote(url, auth_header):
    """{ref: sha} of refs/heads and refs/tags (peeled tags left out). The header goes through
    Git's environment configuration, never its command line."""
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0", GIT_CONFIG_COUNT="1",
               GIT_CONFIG_KEY_0="http.extraHeader", GIT_CONFIG_VALUE_0=f"Authorization: {auth_header}")
    out = subprocess.run(["git", "ls-remote", "--heads", "--tags", url], env=env,
                         capture_output=True, text=True, timeout=300, check=False)
    if out.returncode != 0:
        raise Fail(f"git ls-remote {url}: {out.stderr.strip()[:300]}")
    refs = {}
    for line in out.stdout.splitlines():
        sha, _, ref = line.partition("\t")
        if not ref.endswith("^{}"):
            refs[ref] = sha
    return refs


def ruleset_body(target, owner_type):
    """Every ref of the target: no creation, update, deletion or force-push, except by the
    organization's admins (the owner, whose fine-grained token is the mirror identity); on a
    user's repository, by its admins."""
    actor = ({"actor_type": "OrganizationAdmin", "actor_id": 1, "bypass_mode": "always"}
             if owner_type == "Organization"
             else {"actor_type": "RepositoryRole", "actor_id": 5, "bypass_mode": "always"})
    return {
        "name": RULESET_NAMES[target],
        "target": target,
        "enforcement": "active",
        "conditions": {"ref_name": {"include": ["~ALL"], "exclude": []}},
        "rules": [{"type": "creation"}, {"type": "update"}, {"type": "deletion"},
                  {"type": "non_fast_forward"}],
        "bypass_actors": [actor],
    }


def normalize_ruleset(r):
    def rule(x):
        params = x.get("parameters")
        if params in (None, {}, {"update_allows_fetch_and_merge": False}):
            return {"type": x["type"]}
        return {"type": x["type"], "parameters": params}

    actors = []
    for a in r.get("bypass_actors") or []:
        actor_id = 1 if a.get("actor_type") == "OrganizationAdmin" else a.get("actor_id")
        actors.append((a.get("actor_type"), actor_id, a.get("bypass_mode")))
    ref = (r.get("conditions") or {}).get("ref_name") or {}
    return {
        "name": r.get("name"), "target": r.get("target"), "enforcement": r.get("enforcement"),
        "include": sorted(ref.get("include") or []), "exclude": sorted(ref.get("exclude") or []),
        "rules": sorted((rule(x) for x in r.get("rules") or []), key=lambda x: x["type"]),
        "bypass": sorted(actors),
    }


class Migration:
    def __init__(self, args):
        self.args = args
        self.org, self.repo = args.org, args.repo
        admin = os.environ.get("FORGEJO_ADMIN_USERNAME", "")
        password = os.environ.get("FORGEJO_ADMIN_PASSWORD", "")
        if not admin or not password:
            raise Fail("FORGEJO_ADMIN_USERNAME and FORGEJO_ADMIN_PASSWORD are required")
        self.forge_auth = basic(admin, password)
        self.forge = Api(args.forge_url + "/api/v1", self.forge_auth, "forge", args.dry_run)
        self.read_token = os.environ.get("GITHUB_READ_TOKEN", "")
        self.github = Api(args.github_api, f"Bearer {self.read_token}" if self.read_token else "",
                          "GitHub", args.dry_run)
        self.github_git = f"{args.github_url.rstrip('/')}/{args.github_owner}/{self.repo}.git"
        self.forge_git = f"{(args.forge_git_url or args.forge_url).rstrip('/')}/{self.org}/{self.repo}.git"
        self.result = {}

    # --- GitHub --------------------------------------------------------------------------------

    def github_repo(self):
        if not self.read_token:
            raise Fail("GITHUB_READ_TOKEN is required")
        repo = self.github.get(f"/repos/{self.args.github_owner}/{self.repo}")
        if repo is None:
            raise Fail(f"GitHub has no repository {self.args.github_owner}/{self.repo}, or the read "
                       "token cannot read it (is it among the token's repositories?)")
        return repo

    def github_refs(self):
        return ls_remote(self.github_git, basic("x-access-token", self.read_token))

    def forge_refs(self):
        return ls_remote(self.forge_git, self.forge_auth)

    # --- migrate -------------------------------------------------------------------------------

    def forge_repo(self):
        return self.forge.get(f"/repos/{self.org}/{self.repo}")

    def own_work_on_forge(self, repo):
        """Why the forge copy has something GitHub lacks, or '' when it has nothing of its own."""
        github = set(self.github_refs().values())
        for ref, sha in sorted(self.forge_refs().items()):
            if sha not in github:
                try:
                    # GitHub answers 422 for a commit it does not have.
                    known = self.github.get(f"/repos/{self.args.github_owner}/{self.repo}/commits/{sha}")
                except Fail:
                    known = None
                if not known:
                    return f"{ref} is at {sha[:10]}, a commit GitHub does not have"
        created = repo.get("created_at", "")
        if created:
            since = urllib.parse.quote(created)
            active = self.forge.get(f"/repos/{self.org}/{self.repo}/issues?state=all&since={since}&limit=1")
            if active:
                item = active[0]
                return (f"#{item.get('number')} ({'pull request' if item.get('pull_request') else 'issue'}) "
                        f"changed on the forge on {item.get('updated_at')}, after the import")
        return ""

    def importable(self, github_repo):
        """Fails when Forgejo's migration would fail on GitHub's issue list (see GITHUB_ISSUE_PAGE),
        before anything is deleted or imported."""
        if github_repo.get("has_issues") is False:
            # GitHub answers 410 for the issue list of a repository without issues.
            return
        version = (self.forge.get("/version") or {}).get("version") or ""
        major = re.match(r"v?(\d+)\.", version)
        if major and int(major.group(1)) >= ISSUE_PAGE_FIXED_IN:
            return
        items = len(self.github.pages(f"/repos/{self.args.github_owner}/{self.repo}/issues?state=all",
                                      "per_page"))
        if items and items % GITHUB_ISSUE_PAGE == 0:
            raise Fail(
                f"GitHub lists {items} issues and pull requests on {self.args.github_owner}/{self.repo}, "
                f"a multiple of {GITHUB_ISSUE_PAGE}: Forgejo {version or '(unknown version)'} would read "
                "the first page of issues twice and fail on a duplicate issue number (a bug of its "
                f"GitHub migration before Forgejo {ISSUE_PAGE_FIXED_IN}). Nothing was changed on the forge. "
                "Open one more issue on GitHub (close it at once if it is not needed), then run again")

    def import_repo(self, github_repo):
        log(f"  importing {self.args.github_owner}/{self.repo} from GitHub (code, issues, pull requests, "
            "labels, milestones, releases): this can take a few minutes")
        body = {
            "clone_addr": self.github_git,
            "service": "github",
            "auth_token": self.read_token,
            "repo_owner": self.org,
            "repo_name": self.repo,
            "description": (github_repo.get("description") or "")[:2048],
            # Every repository is private on the forge, whatever its mirror: the forge is not
            # public (docs/forge.md#repositories-move).
            "private": True,
            "mirror": False,
            "issues": True,
            "pull_requests": True,
            "labels": True,
            "milestones": True,
            "releases": True,
            "wiki": False,
            "lfs": False,
        }
        # Synchronous: Forgejo answers once the import is done (or failed, and removed).
        self.forge.call("POST", "/repos/migrate", body, timeout=3600, ok404=False)
        if self.args.dry_run:
            self.result["import"] = "would be imported"
            return
        repo = self.forge_repo()
        if not repo:
            raise Fail("the import answered but the repository is not on the forge")
        if repo.get("empty"):
            raise Fail("the imported repository is empty: delete it on the forge, then run again")
        github, forge = self.github_refs(), self.forge_refs()
        missing = sorted(r for r, s in github.items() if forge.get(r) != s)
        if missing:
            raise Fail(f"the forge copy differs from GitHub on {', '.join(missing[:5])}: run again with --resync")
        issues = repo.get("open_issues_count", 0)
        pulls = repo.get("open_pr_counter", 0)
        self.result["import"] = (f"imported ({len(github)} branches and tags, {issues} open issues, "
                                 f"{pulls} open pull requests)")
        log(f"  {self.result['import']}")

    def migrate(self):
        github_repo = self.github_repo()
        if github_repo.get("archived"):
            raise Fail("the GitHub repository is archived: unarchive it, or leave it out")
        if not self.forge.get(f"/orgs/{self.org}"):
            raise Fail(f"the forge has no organization {self.org}: the accounts (forge-config) create it")
        repo = self.forge_repo()
        if repo is not None and not self.args.resync:
            self.result["import"] = "already on the forge: not touched (--resync to sync it again)"
            log(f"  {self.result['import']}")
            return EXIT_ALREADY
        reimport = repo is None
        if repo is not None:
            reason = self.own_work_on_forge(repo)
            if reason:
                self.result["import"] = f"kept: the forge copy has work of its own ({reason})"
                log(f"  {self.result['import']}")
            else:
                reimport = True
        if reimport:
            # Before the forge copy is deleted: it stays when the import would fail.
            self.importable(github_repo)
            if repo is not None:
                log("  the forge copy has nothing GitHub lacks: deleting it to import it again")
                self.forge.call("DELETE", f"/repos/{self.org}/{self.repo}", ok404=False)
            self.import_repo(github_repo)
        self.ruleset_before_mirror()
        self.mirror()
        return 0

    def ruleset_before_mirror(self):
        """The mirror's rulesets replace the GitHub repository's before its push mirror exists:
        the rulesets of before the forge (required checks that only the forge runs now, branches
        of the agents) would refuse the mirror's pushes to the default branch."""
        plan = self.ruleset_plan()
        if plan is None:
            log(f"  {self.result['ruleset']}")
            return
        _, create, update, delete = plan
        if create is not None and not (create or update or delete):
            self.result["ruleset"] = "in place: only the mirror identity pushes"
            log(f"  {self.result['ruleset']}")
            return
        if self.args.dry_run:
            self.result["ruleset"] = "would be written (the admin token is asked first)"
            log(f"  {self.result['ruleset']}")
            return
        if not os.environ.get("GITHUB_ADMIN_TOKEN"):
            raise Fail("the GitHub rulesets of this repository must be replaced before its push mirror "
                       "exists (its required checks would refuse the mirror's pushes): run again and give "
                       "the admin token")
        read = self.github
        try:
            self.apply_ruleset()
        finally:
            self.github = read

    # --- mirror ---------------------------------------------------------------------------------

    def push_mirrors(self):
        mirrors = self.forge.get(f"/repos/{self.org}/{self.repo}/push_mirrors") or []
        address = self.github_git.lower()
        mine = [m for m in mirrors if (m.get("remote_address") or "").lower().rstrip("/") in
                (address, address[:-4])]
        return mine

    def mirror(self):
        mine = self.push_mirrors()
        repo = self.forge_repo() or {}
        # Every branch and tag, public or private (owner, 2026-12-28): a public repository is
        # simply public, as it was on GitHub.
        what = "every branch and tag"
        token = os.environ.get("GITHUB_MIRROR_TOKEN", "")
        if not token:
            raise Fail("GITHUB_MIRROR_TOKEN is required for the push mirror")
        if self.args.dry_run and not repo:
            self.result["mirror"] = f"would push-mirror {what} to GitHub"
            return
        # The push mirror force-updates (and may prune) GitHub's refs: only when GitHub has
        # nothing the forge lacks, so that nothing pushed to GitHub is lost.
        github, forge = self.github_refs(), self.forge_refs()
        lost = sorted(r for r, s in github.items() if r not in forge)
        changed = sorted(r for r, s in github.items() if r in forge and forge[r] != s)
        behind = []
        for ref in changed:
            # A ref the forge moved since is fine when the forge has GitHub's commit: nothing of
            # GitHub's is lost. One whose GitHub commit the forge never saw is GitHub's own work.
            if not self.forge.get(f"/repos/{self.org}/{self.repo}/git/commits/{github[ref]}"):
                behind.append(ref)
        if lost or behind:
            refs = ", ".join((lost + behind)[:8])
            raise Fail(f"GitHub has work the forge does not ({refs}): the push mirror would erase it. "
                       "Bring it to the forge first (or run again with --resync when the forge has "
                       "nothing of its own), then run again")
        for m in mine:
            log(f"  replacing the push mirror {m.get('remote_name')} (its token too)")
            self.forge.call("DELETE", f"/repos/{self.org}/{self.repo}/push_mirrors/{m['remote_name']}")
        log(f"  adding the push mirror of {what} to {self.github_git} (on every push, and every hour)")
        self.forge.call("POST", f"/repos/{self.org}/{self.repo}/push_mirrors", {
            "remote_address": self.github_git,
            "remote_username": "x-access-token",
            "remote_password": token,
            "interval": PUSH_MIRROR_INTERVAL,
            "sync_on_commit": True,
        }, ok404=False)
        if self.args.dry_run:
            self.result["mirror"] = f"would push-mirror {what} to GitHub"
            return
        try:
            # Synchronous: answers once every push mirror of the repository has pushed.
            self.forge.call("POST", f"/repos/{self.org}/{self.repo}/push_mirrors-sync", ok404=False,
                            timeout=900)
        except Fail as e:
            log(f"  the first push answered an error ({e}): reading the mirror's last error")
        deadline = time.monotonic() + float(os.environ.get("FORGE_MIGRATE_MIRROR_WAIT", "180"))
        while True:
            state = (self.push_mirrors() or [{}])[0]
            error = (state.get("last_error") or "").strip()
            synced = state.get("last_update") and not state["last_update"].startswith("0001")
            if error:
                raise Fail(f"the push mirror failed: {error[:300]} (is the mirror token allowed to push "
                           f"to {self.args.github_owner}/{self.repo}, with Contents and Workflows write?)")
            if synced:
                break
            if time.monotonic() > deadline:
                self.result["mirror"] = f"push mirror of {what} added; its first push has not reported yet"
                log(f"  {self.result['mirror']}")
                return
            time.sleep(3)
        self.result["mirror"] = f"push mirror of {what}, synced"
        log(f"  {self.result['mirror']}")

    # --- ruleset --------------------------------------------------------------------------------

    def ruleset_plan(self):
        """(wanted, to_create, to_update, to_delete), or None when no ruleset applies."""
        github_repo = self.github_repo()
        if github_repo.get("private") and not self.args.rulesets_on_private:
            self.result["ruleset"] = ("none: the GitHub plan has no rulesets on private repositories; "
                                      "the mirror token is the only write access")
            return None
        owner_type = (github_repo.get("owner") or {}).get("type", "Organization")
        wanted = {t: ruleset_body(t, owner_type) for t in RULESET_NAMES}
        path = f"/repos/{self.args.github_owner}/{self.repo}/rulesets"
        try:
            live = self.github.get(f"{path}?includes_parents=false&per_page=100", ok404=False)
        except Fail:
            live = None
        if live is None:
            return wanted, None, None, None
        create, update, delete = [], [], []
        by_name = {r.get("name"): r for r in live}
        for target, body in wanted.items():
            current = by_name.get(body["name"])
            if current is None:
                create.append(target)
                continue
            full = self.github.get(f"{path}/{current['id']}")
            if full is None or normalize_ruleset(full) != normalize_ruleset(body):
                update.append((target, current["id"]))
        names = {b["name"] for b in wanted.values()}
        delete = [(r["id"], r.get("name")) for r in live if r.get("name") not in names]
        return wanted, create, update, delete

    def check_ruleset(self):
        if not self.args.resync and self.forge_repo() is not None:
            # Already moved: migrate leaves it untouched, so no ruleset is written for it now.
            return 0
        plan = self.ruleset_plan()
        if plan is None:
            log(f"  {self.result['ruleset']}")
            return 0
        _, create, update, delete = plan
        if create is None:
            self.result["ruleset"] = "unknown: the read token cannot read the rulesets"
        elif not (create or update or delete):
            self.result["ruleset"] = "in place: only the mirror identity pushes"
            log(f"  {self.result['ruleset']}")
            return 0
        else:
            self.result["ruleset"] = "to write"
        log(f"  ruleset: {self.result['ruleset']}")
        return EXIT_RULESET

    def apply_ruleset(self):
        admin = os.environ.get("GITHUB_ADMIN_TOKEN", "")
        if not admin:
            raise Fail("GITHUB_ADMIN_TOKEN is required to write the ruleset")
        self.github = Api(self.args.github_api, f"Bearer {admin}", "GitHub", self.args.dry_run)
        plan = self.ruleset_plan()
        if plan is None:
            log(f"  {self.result['ruleset']}")
            return 0
        wanted, create, update, delete = plan
        if create is None:
            raise Fail("the admin token cannot read the rulesets: it needs Administration read and write "
                       f"on {self.args.github_owner}/{self.repo}")
        path = f"/repos/{self.args.github_owner}/{self.repo}/rulesets"
        for target in create:
            log(f"  creating the ruleset \"{wanted[target]['name']}\"")
            self.github.call("POST", path, wanted[target], ok404=False)
        for target, rid in update:
            log(f"  updating the ruleset \"{wanted[target]['name']}\"")
            self.github.call("PUT", f"{path}/{rid}", wanted[target], ok404=False)
        for rid, name in delete:
            # The agents' rulesets of before the forge: they would block the mirror (required
            # checks that only the forge runs) or let others push.
            log(f"  deleting the ruleset \"{name}\" (id {rid}): only the mirror identity pushes now")
            self.github.call("DELETE", f"{path}/{rid}", ok404=False)
        self.result["ruleset"] = "in place: only the mirror identity pushes" + (
            f" (removed: {', '.join(n for _, n in delete)})" if delete else "")
        log(f"  {self.result['ruleset']}")
        return 0

    # --- check ----------------------------------------------------------------------------------

    def check(self):
        repo = self.forge_repo()
        if not repo:
            self.result["protections"] = "no repository on the forge"
            return EXIT_FAILED
        default = repo.get("default_branch") or "main"
        rules = self.forge.get(f"/repos/{self.org}/{self.repo}/branch_protections") or []
        names = {r.get("rule_name") or r.get("branch_name") for r in rules}
        status = 0
        if default in names:
            self.result["protections"] = f"applied ({len(rules)} branch rules, {default} protected)"
        else:
            self.result["protections"] = f"MISSING on {default}: the accounts' CronJob (forge-config) has not run"
            status = EXIT_FAILED
        def has_workflows(directory):
            listing = self.forge.get(f"/repos/{self.org}/{self.repo}/contents/{directory}?ref={default}")
            return isinstance(listing, list) and bool(listing)

        if has_workflows(".forgejo/workflows"):
            self.result["ci"] = "on the forge (.forgejo/workflows)"
        elif has_workflows(".github/workflows"):
            self.result["ci"] = ("not moved yet: Forgejo would run .github/workflows, written for GitHub; "
                                 "move it to .forgejo/workflows/")
        else:
            self.result["ci"] = "no workflow"
        mine = self.push_mirrors()
        if mine:
            error = mine[0].get("last_error")
            # A branch filter is left by an earlier version of this command, which kept a public
            # mirror's branches off GitHub: --resync replaces it with the mirror of every branch.
            branches = mine[0].get("branch_filter")
            self.result["mirror_state"] = (f"push mirror, last push {mine[0].get('last_update')}"
                                           + (f", branch filter {branches}" if branches else "")
                                           + (f", error: {error[:200]}" if error else ""))
        else:
            self.result["mirror_state"] = "no push mirror"
        for key in ("protections", "ci"):
            log(f"  {key}: {self.result[key]}")
        return status


def main(argv):
    parser = argparse.ArgumentParser(description="Move a repository from GitHub to the forge.")
    parser.add_argument("--forge-url", required=True)
    parser.add_argument("--org", required=True)
    parser.add_argument("--github-owner", required=True)
    parser.add_argument("--github-api", default="https://api.github.com")
    parser.add_argument("--github-url", default="https://github.com")
    parser.add_argument("--forge-git-url")
    parser.add_argument("--rulesets-on-private", action="store_true")
    parser.add_argument("--resync", action="store_true")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--result")
    parser.add_argument("command", choices=["migrate", "check-ruleset", "apply-ruleset", "check"])
    parser.add_argument("repo")
    args = parser.parse_args(argv)
    status = EXIT_FAILED
    migration = None
    try:
        for name in (args.org, args.github_owner, args.repo):
            if not NAME_RE.match(name) or name.endswith(".git"):
                raise Fail(f"{name} is not a repository or owner name")
        migration = Migration(args)
        status = {
            "migrate": migration.migrate,
            "check-ruleset": migration.check_ruleset,
            "apply-ruleset": migration.apply_ruleset,
            "check": migration.check,
        }[args.command]()
    except Exception as e:  # noqa: BLE001 - every failure goes to the summary, with its reason
        reason = str(e) if isinstance(e, Fail) else f"{type(e).__name__}: {e}"
        print(f"error: {reason}", file=sys.stderr)
        if migration is not None:
            migration.result.setdefault("error", reason)
        elif args.result:
            with open(args.result, "w") as f:
                json.dump({"error": reason}, f)
        status = EXIT_FAILED
    finally:
        if args.result and migration is not None:
            merged = {}
            if os.path.exists(args.result):
                with open(args.result) as f:
                    merged = json.load(f)
            merged.update(migration.result)
            merged["time"] = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
            with open(args.result, "w") as f:
                json.dump(merged, f)
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
