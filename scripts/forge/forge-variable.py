#!/usr/bin/env python3
"""Read or write an Actions variable of a forge repository, as the forge's local admin.

`technocomplex forge-accounts` stores with it the audience of the publication's Authorized
Integration (docs/forge.md#the-tools-image), which the `images` workflow reads as
`vars.FORGE_PUBLISH_AUDIENCE`. A variable is not a secret: every workflow of the repository reads it.

Usage: forge-variable.py --url URL --repo OWNER/REPO NAME          prints `present`, `missing`, or
                                                                   `no-repository`
       forge-variable.py --url URL --repo OWNER/REPO NAME --set    the value from standard input

Environment: FORGEJO_ADMIN_USERNAME, FORGEJO_ADMIN_PASSWORD.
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

NAME_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]{0,99}$")
REPO_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9._-]+$")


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
            return response.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return 404, None
        detail = e.read().decode(errors="replace")[:200]
        raise Fail(f"{method} {path}: HTTP {e.code}: {detail}") from None
    except urllib.error.URLError as e:
        raise Fail(f"{method} {path}: {e.reason}") from None


def main(argv):
    parser = argparse.ArgumentParser(description="Read or write an Actions variable of a repository.")
    parser.add_argument("--url", required=True)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--set", action="store_true")
    parser.add_argument("name")
    args = parser.parse_args(argv)
    try:
        admin = os.environ.get("FORGEJO_ADMIN_USERNAME", "")
        password = os.environ.get("FORGEJO_ADMIN_PASSWORD", "")
        if not admin or not password:
            raise Fail("FORGEJO_ADMIN_USERNAME and FORGEJO_ADMIN_PASSWORD are required")
        if not REPO_RE.match(args.repo):
            raise Fail(f"{args.repo} is not OWNER/REPO")
        if not NAME_RE.match(args.name):
            raise Fail(f"{args.name} is not a variable name")
        base = args.url.rstrip("/")
        auth = "Basic " + base64.b64encode(f"{admin}:{password}".encode()).decode()
        owner, repo = args.repo.split("/", 1)
        repo_path = f"/repos/{urllib.parse.quote(owner)}/{urllib.parse.quote(repo)}"
        if call(base, auth, "GET", repo_path)[0] == 404:
            if args.set:
                raise Fail(f"{args.repo} does not exist")
            print("no-repository")
            return 0
        path = f"{repo_path}/actions/variables/{args.name}"
        status, _ = call(base, auth, "GET", path)
        if not args.set:
            print("missing" if status == 404 else "present")
            return 0
        value = sys.stdin.read().strip()
        if not value or len(value) > 1000:
            raise Fail("no value on standard input")
        # POST creates a variable, PUT updates one.
        call(base, auth, "POST" if status == 404 else "PUT", path, {"value": value})
        print(f"{args.repo}: Actions variable {args.name} written")
    except Fail as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
