#!/usr/bin/env python3
"""Issue the forge tokens of the factory's accounts, each with the scopes of its role.

The accounts are created by the forge-config chart (docs/forge.md#accounts-and-protections);
this script only issues their tokens, through Forgejo's API with the forge's local admin, and
writes each one to a file for the caller to store in the secret store. It is generic: the
instance's own command runs it with the owner's login to the store (docs/forge.md#tokens).

Usage: forge-tokens.py --url URL --out DIR [--optional ROLE]... [--email-domain DOMAIN] ROLE[=USERNAME]...

  ROLE      dev, ops, renovate, release, registry, argocd or forge-mcp (the keys of the chart's
            `accounts`);
            USERNAME defaults to ROLE, as in the chart's defaults. The account of registry (the
            cluster's pull token of the forge's registry) is created here when it does not exist
            yet, as forge-config creates it, so that the runner's pull Secret exists before the
            accounts are turned on; forge-config then adopts it and gives it its team. Or runner-scaler: the token
            KEDA reads the organization's CI queue with, which only an organization owner or an
            admin may read, so it is the local admin's own (no USERNAME), named runner-scaler,
            with the scope read:organization only.
  --url     Forgejo's base URL, for example http://127.0.0.1:3000.
  --out     an existing directory: the token of ROLE is written to DIR/ROLE (mode 600).
  --optional ROLE
            when the account of ROLE does not exist yet, skip it (no DIR/ROLE) instead of
            failing; repeatable.
  --email-domain
            the domain of an account created here (forge-config's emailDomain, default
            noreply.invalid).

Environment: FORGEJO_ADMIN_USERNAME, FORGEJO_ADMIN_PASSWORD.

Each account has one token, named `factory` (the admin's: `runner-scaler`). Issuing it again
replaces it: the previous token stops working at once, since Forgejo never shows a token after its
creation. So the caller asks only for the tokens it does not have. No token value is ever printed.
"""

import argparse
import base64
import secrets
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

TOKEN_NAME = "factory"

# Token scopes per role (product-spec.md#forge, forge identities). `read:user` lets a client
# read its own account (Renovate and Orca ask for it); `read:organization` is what Renovate needs
# to read the organization's labels and teams.
SCOPES = {
    "dev": ["write:repository", "write:issue", "read:user"],
    "ops": ["read:repository", "write:issue", "read:user"],
    "renovate": ["write:repository", "write:issue", "read:user", "read:organization"],
    "release": ["write:repository", "write:package", "read:user"],
    "argocd": ["read:repository"],
    # The forge's MCP server (docs/mcp-servers.md): reads only, whatever tool an agent calls.
    "forge-mcp": ["read:repository", "read:issue", "read:user"],
    # The cluster's pull Secret of the forge's registry (charts/forgejo-runner registry): its team
    # reads the organization's packages only (docs/forge.md#the-tools-image).
    "registry": ["read:package"],
    # GET /orgs/{org}/actions/runners/jobs (KEDA's forgejo-runner scaler): read:organization, from
    # an owner of the organization or an admin (docs/forge.md#tokens).
    "runner-scaler": ["read:organization"],
}
# The role whose token is the local admin's own, and its token's name.
ADMIN_ROLE = "runner-scaler"
# The roles whose account is created here when missing, with forge-config's settings
# (charts/forge-config/scripts/forge_config.py, ensure_account), which a later run of forge-config
# keeps.
CREATED_ROLES = {"registry"}
EMAIL_DOMAIN = "noreply.invalid"
DOMAIN_RE = re.compile(r"^[A-Za-z0-9.-]+$")
NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,38}$")


class Fail(Exception):
    pass


def call(base, auth, method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(base + "/api/v1" + path, data=data, method=method)
    request.add_header("Authorization", auth)
    request.add_header("Accept", "application/json")
    if data is not None:
        request.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            raw = response.read()
            return json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return None
        # Forgejo's error messages name no token value.
        detail = e.read().decode(errors="replace")[:200]
        raise Fail(f"{method} {path}: HTTP {e.code}: {detail}") from None
    except urllib.error.URLError as e:
        raise Fail(f"{method} {path}: {e.reason}") from None


def main(argv):
    parser = argparse.ArgumentParser(description="Issue the forge tokens of the factory's accounts.")
    parser.add_argument("--url", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--optional", action="append", default=[], metavar="ROLE")
    parser.add_argument("--email-domain", default=EMAIL_DOMAIN)
    parser.add_argument("roles", nargs="+", metavar="ROLE[=USERNAME]")
    args = parser.parse_args(argv)
    try:
        admin = os.environ.get("FORGEJO_ADMIN_USERNAME", "")
        password = os.environ.get("FORGEJO_ADMIN_PASSWORD", "")
        if not admin or not password:
            raise Fail("FORGEJO_ADMIN_USERNAME and FORGEJO_ADMIN_PASSWORD are required")
        if not DOMAIN_RE.match(args.email_domain):
            raise Fail(f"--email-domain {args.email_domain} is not a domain")
        if not os.path.isdir(args.out):
            raise Fail(f"--out {args.out} is not a directory")
        wanted = []
        for item in args.roles:
            role, _, username = item.partition("=")
            if role not in SCOPES:
                raise Fail(f"unknown role {role}: one of {', '.join(SCOPES)}")
            if role == ADMIN_ROLE:
                if username:
                    raise Fail(f"{role} is the local admin's own token: no USERNAME")
                username = admin
            username = username or role
            if not NAME_RE.match(username):
                raise Fail(f"{username} is not a valid Forgejo name")
            wanted.append((role, username))
        base = args.url.rstrip("/")
        auth = "Basic " + base64.b64encode(f"{admin}:{password}".encode()).decode()
        # Every account is checked before any token is replaced.
        missing = []
        for role, username in wanted:
            user = call(base, auth, "GET", f"/users/{urllib.parse.quote(username)}")
            if user is None and role == ADMIN_ROLE:
                raise Fail("the local admin (FORGEJO_ADMIN_USERNAME) does not exist")
            if user is None and role in args.optional:
                # Skipped, not an error: a role added by a newer version, whose account the
                # forge-config CronJob has not created yet.
                print(f"skipped {role}: the account {username} does not exist yet (the forge-config "
                      "CronJob creates it)")
                missing.append(role)
                continue
            if user is None and role in CREATED_ROLES:
                call(base, auth, "POST", "/admin/users", {
                    "username": username, "email": f"{username}@{args.email_domain}", "full_name": username,
                    # Never stored: the account works with its token only.
                    "password": secrets.token_urlsafe(48), "must_change_password": False,
                    "restricted": True, "visibility": "private", "send_notify": False,
                })
                call(base, auth, "PATCH", f"/admin/users/{urllib.parse.quote(username)}", {
                    "login_name": username, "source_id": 0, "admin": False, "restricted": True,
                    "max_repo_creation": 0, "allow_create_organization": False, "allow_git_hook": False,
                    "allow_import_local": False, "visibility": "private",
                })
                print(f"created the account {username} ({role}); forge-config gives it its team")
                user = call(base, auth, "GET", f"/users/{urllib.parse.quote(username)}")
            if user is None:
                raise Fail(f"the account {username} ({role}) does not exist yet: the forge-config "
                           "CronJob creates it (docs/forge.md#accounts-and-protections)")
            if role != ADMIN_ROLE and (user.get("is_admin") or username == admin):
                raise Fail(f"{username} is an admin of the forge: no token is issued for it")
        wanted = [(role, username) for role, username in wanted if role not in missing]
        for role, username in wanted:
            user_path = f"/users/{urllib.parse.quote(username)}/tokens"
            name = ADMIN_ROLE if role == ADMIN_ROLE else TOKEN_NAME
            # Deleted by name, whether it exists or not (a missing one answers 404).
            call(base, auth, "DELETE", f"{user_path}/{name}")
            token = call(base, auth, "POST", user_path, {"name": name, "scopes": SCOPES[role]})
            value = (token or {}).get("sha1", "")
            if not re.fullmatch(r"[0-9a-f]{40}", value):
                raise Fail(f"Forgejo returned no token for {username}")
            path = os.path.join(args.out, role)
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as f:
                f.write(value)
            # The admin's name stays out of the output, like the rest of its login.
            who = "the local admin" if role == ADMIN_ROLE else username
            print(f"issued the token of {role} ({who}), scopes {' '.join(SCOPES[role])}")
    except Fail as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
