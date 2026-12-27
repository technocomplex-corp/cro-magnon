#!/usr/bin/env python3
"""Issue the forge tokens of the factory's accounts, each with the scopes of its role.

The accounts are created by the forge-config chart (docs/forge.md#accounts-and-protections);
this script only issues their tokens, through Forgejo's API with the forge's local admin, and
writes each one to a file for the caller to store in the secret store. It is generic: the
instance's own command runs it with the owner's login to the store (docs/forge.md#tokens).

Usage: forge-tokens.py --url URL --out DIR ROLE[=USERNAME]...

  ROLE      dev, ops, renovate, release or argocd (the keys of the chart's `accounts`);
            USERNAME defaults to ROLE, as in the chart's defaults.
  --url     Forgejo's base URL, for example http://127.0.0.1:3000.
  --out     an existing directory: the token of ROLE is written to DIR/ROLE (mode 600).

Environment: FORGEJO_ADMIN_USERNAME, FORGEJO_ADMIN_PASSWORD.

Each account has one token, named `factory`. Issuing it again replaces it: the previous token
stops working at once, since Forgejo never shows a token after its creation. So the caller asks
only for the tokens it does not have. No token value is ever printed.
"""

import argparse
import base64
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
}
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
    parser.add_argument("roles", nargs="+", metavar="ROLE[=USERNAME]")
    args = parser.parse_args(argv)
    try:
        admin = os.environ.get("FORGEJO_ADMIN_USERNAME", "")
        password = os.environ.get("FORGEJO_ADMIN_PASSWORD", "")
        if not admin or not password:
            raise Fail("FORGEJO_ADMIN_USERNAME and FORGEJO_ADMIN_PASSWORD are required")
        if not os.path.isdir(args.out):
            raise Fail(f"--out {args.out} is not a directory")
        wanted = []
        for item in args.roles:
            role, _, username = item.partition("=")
            username = username or role
            if role not in SCOPES:
                raise Fail(f"unknown role {role}: one of {', '.join(SCOPES)}")
            if not NAME_RE.match(username):
                raise Fail(f"{username} is not a valid Forgejo name")
            wanted.append((role, username))
        base = args.url.rstrip("/")
        auth = "Basic " + base64.b64encode(f"{admin}:{password}".encode()).decode()
        # Every account is checked before any token is replaced.
        for role, username in wanted:
            user = call(base, auth, "GET", f"/users/{urllib.parse.quote(username)}")
            if user is None:
                raise Fail(f"the account {username} ({role}) does not exist yet: the forge-config "
                           "CronJob creates it (docs/forge.md#accounts-and-protections)")
            if user.get("is_admin") or username == admin:
                raise Fail(f"{username} is an admin of the forge: no token is issued for it")
        for role, username in wanted:
            user_path = f"/users/{urllib.parse.quote(username)}/tokens"
            tokens = call(base, auth, "GET", f"{user_path}?limit=50") or []
            if any(t.get("name") == TOKEN_NAME for t in tokens):
                call(base, auth, "DELETE", f"{user_path}/{TOKEN_NAME}")
            token = call(base, auth, "POST", user_path, {"name": TOKEN_NAME, "scopes": SCOPES[role]})
            value = (token or {}).get("sha1", "")
            if not re.fullmatch(r"[0-9a-f]{40}", value):
                raise Fail(f"Forgejo returned no token for {username}")
            path = os.path.join(args.out, role)
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as f:
                f.write(value)
            print(f"issued the token of {role} ({username}), scopes {' '.join(SCOPES[role])}")
    except Fail as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
