#!/usr/bin/env python3
"""Apply the forge's accounts, teams and protections through Forgejo's API (docs/forge.md#accounts-and-protections).

Reads the desired state from a JSON file (rendered by the chart from its values) and makes the
forge match it, changing only what differs, so that every run after the first changes nothing:

1. the organization; its Owners team holds the owners and the admin, nobody else;
2. one account per entry of `accounts`: created when missing (with a random password that is
   never stored: the accounts work with tokens), then kept a non-admin, restricted account that
   may create no repository. An account the owner blocks (prohibit login) stays blocked;
3. one team per account, named after it, with its units, and the account as its only member;
   an account is in no other team of the organization;
4. on every repository of the organization, branch and tag protections:
   - the default branch: pushes by the owners (and the accounts with `pushDefaultBranch`),
     merges by the owners after their approval, required checks on the repositories that match
     `requiredChecks.repositories`;
   - every other branch except the agents' prefixes (`branchPrefixes` of the accounts): pushes
     by the owners only. Forgejo forbids deleting or force-pushing a protected branch, whoever
     pushes, so the agents' prefixes are left unprotected and everything else is covered by the
     globs of `complement_globs`;
   - tags: `*` for the owners only, plus the patterns of the accounts with `tags`;
   any other protection rule is deleted; an archived repository is left as it is;
5. then each account's team gets the repositories it matches: a read-only team that matches
   every repository includes all of them, new ones on creation; a team that can write gets a
   repository only once that repository is protected, so that a new repository is never
   writable by an agent before its protections exist.

Environment: FORGEJO_URL, FORGEJO_ADMIN_USERNAME, FORGEJO_ADMIN_PASSWORD (the forge's local
admin). Usage: forge_config.py CONFIG.json [--dry-run]. With --dry-run, it reads the forge and
prints what it would change, and changes nothing. It never prints a secret.
"""

import base64
import fnmatch
import json
import os
import re
import secrets
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,38}$")
PREFIX_RE = re.compile(r"^[a-z0-9][a-z0-9._-]*/$")
TEAM_PERMISSIONS = ("read", "write")
UNIT_ACCESS = ("read", "write")
UNITS = {
    "repo.code", "repo.issues", "repo.pulls", "repo.releases", "repo.wiki", "repo.ext_issues",
    "repo.ext_wiki", "repo.projects", "repo.packages", "repo.actions",
}


class Fail(Exception):
    pass


# --- Desired state ---------------------------------------------------------------------------


# Longest rule name: Forgejo stores it in a VARCHAR(255) column (`branch_name`).
MAX_RULE_NAME = 255


def complement_globs(prefixes, max_length=MAX_RULE_NAME):
    """Globs that together match every branch name that starts with none of `prefixes`.

    Forgejo matches a protection rule with gobwas/glob and `/` as separator. For each node of
    the prefixes' trie that is not a whole prefix, a name either ends there (the node's own
    text) or goes on with a character that leaves the trie (`node[!children]**`). One glob per
    first character keeps each rule name short; a glob longer than `max_length` is split into
    one for its node and one per child, and so on. The globs do not overlap the prefixes, so
    their order does not matter.
    """
    trie = {}
    for prefix in prefixes:
        node = trie
        for char in prefix:
            node = node.setdefault(char, {})
        node[""] = {}

    def walk(text, node, out):
        if "" in node:  # a whole prefix: everything below it is allowed
            return
        children = sorted(k for k in node if k)
        out.append(text)
        out.append(f"{text}[!{''.join(children)}]**")
        for char in children:
            walk(text + char, node[char], out)

    def group(text, node, globs):
        out = []
        walk(text, node, out)
        glob = "{" + ",".join(out) + "}"
        if len(glob) <= max_length or "" in node:
            globs.append(glob)
            return
        children = sorted(k for k in node if k)
        globs.append("{" + f"{text},{text}[!{''.join(children)}]**" + "}")
        for char in children:
            if "" not in node[char]:
                group(text + char, node[char], globs)

    if not trie:
        return ["**"]
    globs = [f"[!{''.join(sorted(trie))}]**"]
    for char in sorted(trie):
        group(char, trie[char], globs)
    for glob in globs:
        if len(glob) > max_length:
            raise Fail(f"branch protection glob longer than {max_length} characters: {glob}")
    return globs


def load_config(path):
    with open(path, encoding="utf-8") as f:
        config = json.load(f)
    org = config.get("organization", {})
    if not NAME_RE.match(org.get("name", "")):
        raise Fail("organization.name is not a valid Forgejo name")
    if org.get("visibility", "private") not in ("private", "limited", "public"):
        raise Fail("organization.visibility must be private, limited or public")
    for owner in config.get("owners", []):
        if not NAME_RE.match(owner):
            raise Fail(f"owners: {owner!r} is not a valid Forgejo name")
    accounts = config.get("accounts", {})
    usernames = set()
    prefixes = set()
    for key, account in accounts.items():
        name = account.get("username", "")
        if not NAME_RE.match(name):
            raise Fail(f"accounts.{key}.username is not a valid Forgejo name")
        if name in usernames or name in config.get("owners", []):
            raise Fail(f"accounts.{key}.username {name} is used twice")
        usernames.add(name)
        team = account.get("team", {})
        if team.get("permission") not in TEAM_PERMISSIONS:
            raise Fail(f"accounts.{key}.team.permission must be read or write")
        for unit, access in team.get("units", {}).items():
            if unit not in UNITS or access not in UNIT_ACCESS:
                raise Fail(f"accounts.{key}.team.units: {unit}: {access} is not a unit and an access")
            if team["permission"] == "read" and access == "write" and unit != "repo.issues":
                # A read team writes nothing but issues (Ops): anything else would need write.
                raise Fail(f"accounts.{key}: a read team may write issues only, not {unit}")
        for prefix in account.get("branchPrefixes", []):
            if not PREFIX_RE.match(prefix):
                raise Fail(f"accounts.{key}.branchPrefixes: {prefix!r} must look like feat/")
            if team["permission"] != "write":
                raise Fail(f"accounts.{key}: branchPrefixes need a write team")
            prefixes.add(prefix)
        if (account.get("pushDefaultBranch") or account.get("tags")) and team["permission"] != "write":
            raise Fail(f"accounts.{key}: pushDefaultBranch and tags need a write team")
        for pattern in account.get("tags", []):
            if not pattern or pattern == "*":
                raise Fail(f"accounts.{key}.tags: {pattern!r}: the tag pattern * is the owners' only")
    for a in prefixes:
        for b in prefixes:
            if a != b and b.startswith(a):
                raise Fail(f"branch prefixes {a} and {b} overlap")
    config["_prefixes"] = sorted(prefixes)
    complement_globs(config["_prefixes"])  # fails before any write when a rule cannot fit
    return config


# --- Forgejo API ------------------------------------------------------------------------------


SESSION_PREFIX = "forge-config-"
SESSION_SCOPES = ["write:admin", "write:organization", "write:repository", "write:user"]
# A run lasts at most 30 minutes (activeDeadlineSeconds): an older session token was left by a run
# that was killed.
SESSION_MAX_AGE = 3600


class Forge:
    def __init__(self, url, username, password, dry_run):
        self.base = url.rstrip("/") + "/api/v1"
        self.username = username
        self.basic = "Basic " + base64.b64encode(f"{username}:{password}".encode()).decode()
        self.auth = self.basic
        self.dry_run = dry_run
        self.changes = 0

    def login(self):
        """Use a token of the admin for this run: Forgejo hashes the password of each request
        made with it, about a second each. Each run has its own token, named after its start, so
        that two runs at once (a manual Job during a scheduled one) do not revoke each other's;
        the tokens of runs that were killed are deleted. Not in a dry run, which writes nothing."""
        if self.dry_run:
            return
        path = f"/users/{q(self.username)}/tokens"
        now = int(time.time())
        for token in self.call("GET", f"{path}?limit=50") or []:
            match = re.fullmatch(re.escape(SESSION_PREFIX) + r"(\d+)-[0-9a-f]+", token.get("name", ""))
            if match and now - int(match.group(1)) > SESSION_MAX_AGE:
                self.call("DELETE", f"{path}/{q(token['name'])}", ok=(204, 404))
        self.session = f"{SESSION_PREFIX}{now}-{secrets.token_hex(4)}"
        token = self.call("POST", path, {"name": self.session, "scopes": SESSION_SCOPES})
        self.auth = f"token {token['sha1']}"

    def logout(self):
        if self.auth != self.basic:
            self.auth = self.basic
            self.call("DELETE", f"/users/{q(self.username)}/tokens/{q(self.session)}", ok=(204, 404))

    def call(self, method, path, body=None, ok=(200, 201, 204), write=False):
        if write:
            self.changes += 1
            if self.dry_run:
                return None
        data = None if body is None else json.dumps(body).encode()
        request = urllib.request.Request(self.base + path, data=data, method=method)
        request.add_header("Authorization", self.auth)
        request.add_header("Accept", "application/json")
        if data is not None:
            request.add_header("Content-Type", "application/json")
        for attempt in range(5):
            try:
                with urllib.request.urlopen(request, timeout=60) as response:
                    raw = response.read()
                    return json.loads(raw) if raw else None
            except urllib.error.HTTPError as e:
                if e.code in ok:
                    return None
                # A POST is not retried: it may have been applied before its answer was lost.
                if e.code >= 500 and attempt < 4 and method != "POST":
                    time.sleep(2 * (attempt + 1))
                    continue
                detail = e.read().decode(errors="replace")[:300]
                raise Fail(f"{method} {path}: HTTP {e.code}: {detail}") from None
            except urllib.error.URLError as e:
                if attempt < 4 and method != "POST":
                    time.sleep(2 * (attempt + 1))
                    continue
                raise Fail(f"{method} {path}: {e.reason}") from None
        raise Fail(f"{method} {path}: no answer")

    def get(self, path):
        return self.call("GET", path)

    def exists(self, path):
        try:
            self.get(path)
            return True
        except Fail as e:
            if "HTTP 404" in str(e):
                return False
            raise

    def pages(self, path):
        sep = "&" if "?" in path else "?"
        page, items = 1, []
        while True:
            batch = self.get(f"{path}{sep}limit=50&page={page}") or []
            items.extend(batch)
            if len(batch) < 50:
                return items
            page += 1

    def wait(self, seconds=300):
        deadline = time.time() + seconds
        while True:
            try:
                urllib.request.urlopen(self.base.rsplit("/api/v1", 1)[0] + "/api/healthz", timeout=10).read()
                return
            except (urllib.error.URLError, OSError):
                if time.time() > deadline:
                    raise Fail("Forgejo does not answer") from None
                time.sleep(5)


def q(text):
    return urllib.parse.quote(text, safe="")


def log(message):
    print(message, flush=True)


# --- Organization, accounts, teams -------------------------------------------------------------


def ensure_organization(forge, config, admin):
    org = config["organization"]
    name = org["name"]
    visibility = org.get("visibility", "private")
    current = forge.get(f"/orgs/{q(name)}") if forge.exists(f"/orgs/{q(name)}") else None
    if current is None:
        log(f"organization {name}: create")
        forge.call("POST", "/orgs", {
            "username": name, "full_name": org.get("fullName", ""), "visibility": visibility,
            "repo_admin_change_team_access": False,
        }, write=True)
    elif current.get("visibility") != visibility or current.get("repo_admin_change_team_access"):
        log(f"organization {name}: update visibility and team access")
        forge.call("PATCH", f"/orgs/{q(name)}", {
            "visibility": visibility, "repo_admin_change_team_access": False,
        }, write=True)
    owners = config.get("owners") or [admin]
    for owner in owners:
        user = forge.get(f"/users/{q(owner)}") if forge.exists(f"/users/{q(owner)}") else None
        if user is None:
            raise Fail(f"owner {owner} has no account on the forge")
    return owners


def teams_by_name(forge, org):
    if forge.dry_run and not forge.exists(f"/orgs/{q(org)}"):
        return {}
    return {t["name"]: t for t in forge.pages(f"/orgs/{q(org)}/teams")}


def ensure_owners_team(forge, owners, admin, teams):
    """The organization's owners are the owners and the admin that runs this, nobody else."""
    team = teams.get("Owners")
    if team is None or team.get("id") is None:
        return
    members = {m["login"] for m in forge.pages(f"/teams/{team['id']}/members")}
    for owner in owners:
        if owner not in members:
            log(f"team Owners: add {owner}")
            forge.call("PUT", f"/teams/{team['id']}/members/{q(owner)}", write=True)
    for member in sorted(members - set(owners) - {admin}):
        log(f"team Owners: remove {member}")
        forge.call("DELETE", f"/teams/{team['id']}/members/{q(member)}", write=True)


def ensure_account(forge, key, account, email_domain):
    name = account["username"]
    user = forge.get(f"/users/{q(name)}") if forge.exists(f"/users/{q(name)}") else None
    if user is None:
        log(f"account {name} ({key}): create")
        forge.call("POST", "/admin/users", {
            "username": name,
            "email": f"{name}@{email_domain}",
            "full_name": account.get("fullName", name),
            # Never stored: the account signs in with its tokens only.
            "password": secrets.token_urlsafe(48),
            "must_change_password": False,
            "restricted": True,
            "visibility": "private",
            "send_notify": False,
        }, write=True)
        user = {}
    # Never `prohibit_login` nor `active`: the owner may block an account in Forgejo (a leaked
    # token, the circuit breaker of the agents), and a run must not unblock it.
    wanted = {"is_admin": False, "restricted": True, "full_name": account.get("fullName", name)}
    drift = sorted(k for k, v in wanted.items() if user and user.get(k) != v)
    if drift:
        log(f"account {name}: reset {', '.join(drift)}")
    changed = bool(drift) or not user
    if forge.dry_run and not changed:
        return
    # Sent at every run: the API does not show the repository limit, and the request is
    # idempotent. It counts as a change only when something it shows differed.
    forge.call("PATCH", f"/admin/users/{q(name)}", {
        "login_name": name, "source_id": 0, "full_name": account.get("fullName", name),
        "admin": False, "restricted": True, "max_repo_creation": 0, "allow_create_organization": False, "allow_git_hook": False,
        "allow_import_local": False, "visibility": "private",
    }, write=changed)


def team_wants_all(account):
    team = account["team"]
    return team["permission"] == "read" and account.get("repositories", ["*"]) == ["*"]


def ensure_team(forge, org, key, account, teams):
    team_def = account["team"]
    name = account["username"]
    body = {
        "name": name,
        "description": account.get("description", f"Account {account['username']} ({key})"),
        "permission": team_def["permission"],
        "units_map": team_def.get("units", {}),
        "includes_all_repositories": team_wants_all(account),
        "can_create_org_repo": False,
    }
    team = teams.get(name)
    if team is None:
        log(f"team {name}: create")
        created = forge.call("POST", f"/orgs/{q(org)}/teams", body, write=True)
        team = created or {"id": None, "name": name}
        teams[name] = team
    else:
        # Forgejo derives the permission it reports from the units: compare the units only.
        same = (
            (team.get("units_map") or {}) == body["units_map"]
            and bool(team.get("includes_all_repositories")) == body["includes_all_repositories"]
            and not team.get("can_create_org_repo")
        )
        if not same:
            log(f"team {name}: update permission and units")
            forge.call("PATCH", f"/teams/{team['id']}", body, write=True)
    if team.get("id") is None:
        return team
    members = {m["login"] for m in forge.pages(f"/teams/{team['id']}/members")}
    for member in sorted(members - {account["username"]}):
        log(f"team {name}: remove {member}")
        forge.call("DELETE", f"/teams/{team['id']}/members/{q(member)}", write=True)
    if account["username"] not in members:
        log(f"team {name}: add {account['username']}")
        forge.call("PUT", f"/teams/{team['id']}/members/{q(account['username'])}", write=True)
    return team


def remove_from_other_teams(forge, accounts, own_team_names, teams):
    usernames = {a["username"] for a in accounts.values()}
    for name, team in teams.items():
        if team.get("id") is None:
            continue
        for member in forge.pages(f"/teams/{team['id']}/members"):
            login = member["login"]
            if login in usernames and own_team_names.get(login) != name:
                log(f"team {name}: remove {login}, which belongs to its own team only")
                forge.call("DELETE", f"/teams/{team['id']}/members/{q(login)}", write=True)


# --- Protections ---------------------------------------------------------------------------------


def branch_rules(config, repo, owners, writers):
    """The protection rules of a repository, by name. `writers`: accounts whose team can write to
    it now (Forgejo drops from a whitelist any user without write access)."""
    accounts = config["accounts"].values()
    checks = config.get("requiredChecks", {})
    required = [c for c in checks.get("contexts", [])]
    check_here = bool(required) and any(
        fnmatch.fnmatchcase(repo["name"], p) for p in checks.get("repositories", []))
    base = {
        "enable_push": True,
        "enable_push_whitelist": True,
        "push_whitelist_teams": [],
        "push_whitelist_deploy_keys": False,
        "enable_merge_whitelist": True,
        "merge_whitelist_usernames": sorted(owners),
        "merge_whitelist_teams": [],
        "enable_status_check": False,
        "status_check_contexts": [],
        "required_approvals": 0,
        "enable_approvals_whitelist": False,
        "approvals_whitelist_username": [],
        "approvals_whitelist_teams": [],
        "block_on_rejected_reviews": False,
        "block_on_official_review_requests": False,
        "block_on_outdated_branch": False,
        "dismiss_stale_approvals": False,
        "ignore_stale_approvals": False,
        "require_signed_commits": False,
        "protected_file_patterns": "",
        "unprotected_file_patterns": "",
        "apply_to_admins": False,
    }
    default_push = sorted(set(owners) | {
        a["username"] for a in accounts if a.get("pushDefaultBranch") and a["username"] in writers})
    rules = {
        repo["default_branch"]: dict(base, **{
            "push_whitelist_usernames": default_push,
            "required_approvals": int(config.get("requiredApprovals", 1)),
            "enable_approvals_whitelist": True,
            "approvals_whitelist_username": sorted(owners),
            "block_on_rejected_reviews": True,
            "dismiss_stale_approvals": True,
            "enable_status_check": check_here,
            "status_check_contexts": sorted(required) if check_here else [],
        }),
    }
    for glob in complement_globs(config["_prefixes"]):
        rules[glob] = dict(base, push_whitelist_usernames=sorted(owners))
    return rules


def tag_rules(config, owners, writers):
    rules = {"*": set(owners)}
    for account in config["accounts"].values():
        for pattern in account.get("tags", []):
            rules.setdefault(pattern, set(owners))
            if account["username"] in writers:
                rules[pattern].add(account["username"])
    return {k: sorted(v) for k, v in rules.items()}


def rule_differs(current, wanted):
    for key, value in wanted.items():
        have = current.get(key)
        if isinstance(value, list):
            have = sorted(have or [])
        elif isinstance(value, str):
            have = have or ""
        elif isinstance(value, bool):
            have = bool(have)
        elif isinstance(value, int):
            have = int(have or 0)
        if have != value:
            return True
    return False


def ensure_protections(forge, config, repo, owners, writers):
    full = repo["full_name"]
    path = f"/repos/{q(repo['owner']['login'])}/{q(repo['name'])}"
    wanted = branch_rules(config, repo, owners, writers)
    current = {r["rule_name"]: r for r in forge.get(f"{path}/branch_protections") or []}
    # The new rules first, then the old ones deleted: a change of the prefixes leaves no moment
    # when a branch outside them is unprotected.
    for name, rule in wanted.items():
        if name not in current:
            log(f"{full}: create branch rule {name}")
            forge.call("POST", f"{path}/branch_protections", dict(rule, rule_name=name), write=True)
        elif rule_differs(current[name], rule):
            log(f"{full}: update branch rule {name}")
            forge.call("PATCH", f"{path}/branch_protections/{q(name)}", rule, write=True)
    for name in sorted(set(current) - set(wanted)):
        log(f"{full}: delete branch rule {name}")
        forge.call("DELETE", f"{path}/branch_protections/{q(name)}", write=True)
    wanted_tags = tag_rules(config, owners, writers)
    tags = forge.get(f"{path}/tag_protections") or []
    seen = set()
    for tag in tags:
        pattern = tag["name_pattern"]
        if pattern not in wanted_tags or pattern in seen:
            log(f"{full}: delete tag rule {pattern}")
            forge.call("DELETE", f"{path}/tag_protections/{tag['id']}", write=True)
            continue
        seen.add(pattern)
        if sorted(tag.get("whitelist_usernames") or []) != wanted_tags[pattern] or tag.get("whitelist_teams"):
            log(f"{full}: update tag rule {pattern}")
            forge.call("PATCH", f"{path}/tag_protections/{tag['id']}", {
                "name_pattern": pattern, "whitelist_usernames": wanted_tags[pattern],
                "whitelist_teams": [],
            }, write=True)
    for pattern in sorted(set(wanted_tags) - seen):
        log(f"{full}: create tag rule {pattern}")
        forge.call("POST", f"{path}/tag_protections", {
            "name_pattern": pattern, "whitelist_usernames": wanted_tags[pattern], "whitelist_teams": [],
        }, write=True)


def ensure_team_repositories(forge, org, account, team, repos):
    """Explicit repositories of a team that does not include them all. An archived repository
    is left as it is: it keeps its teams, and gets none."""
    if team_wants_all(account) or team.get("id") is None:
        return
    patterns = account.get("repositories", ["*"])
    current = {r["name"] for r in forge.pages(f"/teams/{team['id']}/repos")}
    archived = {r["name"] for r in repos if r.get("archived")}
    wanted = {r["name"] for r in repos if any(fnmatch.fnmatchcase(r["name"], p) for p in patterns)}
    for name in sorted(current - wanted - archived):
        log(f"team {team['name']}: remove {org}/{name}")
        forge.call("DELETE", f"/teams/{team['id']}/repos/{q(org)}/{q(name)}", write=True)
    for name in sorted(wanted - current - archived):
        log(f"team {team['name']}: add {org}/{name}")
        forge.call("PUT", f"/teams/{team['id']}/repos/{q(org)}/{q(name)}", write=True)


def writers_of(forge, config, repo, teams):
    """Accounts whose team can write to the repository now."""
    out = set()
    for account in config["accounts"].values():
        team = teams.get(account["username"])
        if not team or team.get("id") is None or account["team"]["permission"] != "write":
            continue
        if forge.exists(f"/teams/{team['id']}/repos/{q(repo['owner']['login'])}/{q(repo['name'])}"):
            out.add(account["username"])
    return out


# --- Main ------------------------------------------------------------------------------------------


def run(config, forge, admin):
    org = config["organization"]["name"]
    accounts = config["accounts"]
    for account in accounts.values():
        if account["username"] in {admin, *config.get("owners", [])}:
            # It would be made a restricted non-admin account: the forge would lose its admin.
            raise Fail(f"the account {account['username']} is the forge's admin or an owner")
    owners = ensure_organization(forge, config, admin)
    for key, account in accounts.items():
        ensure_account(forge, key, account, config.get("emailDomain", "noreply.invalid"))
    teams = teams_by_name(forge, org)
    ensure_owners_team(forge, owners, admin, teams)
    own = {}
    for key, account in accounts.items():
        team = ensure_team(forge, org, key, account, teams)
        own[account["username"]] = team["name"]
    remove_from_other_teams(forge, accounts, own, teams)

    if forge.dry_run and not forge.exists(f"/orgs/{q(org)}"):
        repos = []
    else:
        repos = forge.pages(f"/orgs/{q(org)}/repos")
    # Protections first, with the accounts that can already write; then the teams get the
    # repositories; then the whitelists gain the accounts that can now write.
    active = []
    for repo in repos:
        if repo.get("archived"):
            log(f"{repo['full_name']}: archived, protections left as they are")
            continue
        active.append(repo)
        ensure_protections(forge, config, repo, owners, writers_of(forge, config, repo, teams))
    for account in accounts.values():
        ensure_team_repositories(forge, org, account, teams[account["username"]], repos)
    for repo in active:
        ensure_protections(forge, config, repo, owners, writers_of(forge, config, repo, teams))
    return len(repos)


def main(argv):
    args = [a for a in argv if a != "--dry-run"]
    dry_run = len(args) != len(argv)
    if len(args) != 1:
        print("usage: forge_config.py CONFIG.json [--dry-run]", file=sys.stderr)
        return 2
    try:
        config = load_config(args[0])
        url = os.environ.get("FORGEJO_URL", "")
        admin = os.environ.get("FORGEJO_ADMIN_USERNAME", "")
        password = os.environ.get("FORGEJO_ADMIN_PASSWORD", "")
        if not url or not admin or not password:
            raise Fail("FORGEJO_URL, FORGEJO_ADMIN_USERNAME and FORGEJO_ADMIN_PASSWORD are required")
        forge = Forge(url, admin, password, dry_run)
        forge.wait()
        forge.login()
        try:
            repos = run(config, forge, admin)
        finally:
            forge.logout()
    except Fail as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    verb = "would change" if dry_run else "changed"
    print(f"done: {repos} repositories, {verb} {forge.changes} items", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
