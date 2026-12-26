#!/usr/bin/env python3
"""Checks of the monthly restore test (docs/forge.md#restore-test).

Compares the copy restored in this pod (Forgejo on 127.0.0.1:3000, started from the latest
snapshot) with the live forge, both read with the admin account:

1. every repository of the live forge created before the snapshot is in the copy;
2. the head of `main` of the chosen repositories matches the live forge, or is an ancestor of
   it whose missing commits were committed at most MAX_BEHIND before the snapshot;
3. the number of issues and pull requests of the copy is close to the live one.

Exits non-zero on any failure, so that the Job fails and the alerts see it.
"""

import base64
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone

COPY = "http://127.0.0.1:3000"
LIVE = os.environ["LIVE_URL"].rstrip("/")
AUTH = "Basic " + base64.b64encode(
    f"{os.environ['ADMIN_USERNAME']}:{os.environ['ADMIN_PASSWORD']}".encode()).decode()


def duration(text):
    units = {"s": 1, "m": 60, "h": 3600, "d": 86400}
    match = re.fullmatch(r"(\d+)([smhd])", text.strip())
    if not match:
        sys.exit(f"error: bad duration {text!r}")
    return int(match.group(1)) * units[match.group(2)]


def timestamp(text):
    # Forgejo and restic write RFC 3339; restic adds nanoseconds, which fromisoformat refuses.
    text = re.sub(r"(\.\d{6})\d+", r"\1", text.replace("Z", "+00:00"))
    return datetime.fromisoformat(text).timestamp()


def get(base, path, allow_404=False):
    request = urllib.request.Request(base + "/api/v1" + path, headers={"Authorization": AUTH})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.load(response), response.headers
    except urllib.error.HTTPError as error:
        if allow_404 and error.code == 404:
            return None, None
        raise


def repositories(base):
    repos, page = {}, 1
    while True:
        result, _ = get(base, f"/repos/search?limit=50&page={page}")
        if not result["data"]:
            return repos
        for repo in result["data"]:
            repos[repo["full_name"]] = repo
        page += 1


def count(base, repo, kind):
    # 404 when the repository has its issues or pull requests unit turned off.
    _, headers = get(base, f"/repos/{repo}/issues?state=all&type={kind}&limit=1", allow_404=True)
    return int(headers.get("X-Total-Count", "0")) if headers else 0


def main_head(base, repo):
    branch, _ = get(base, f"/repos/{repo}/branches/main", allow_404=True)
    if branch is None:
        return None
    return branch["commit"]["id"], branch["commit"]["timestamp"]


def wait_for_copy():
    for _ in range(60):
        try:
            with urllib.request.urlopen(COPY + "/api/healthz", timeout=5):
                return
        except OSError:
            time.sleep(5)
    sys.exit("error: the restored copy does not answer")


def main():
    with open("/work/snapshot.json", encoding="utf-8") as f:
        snapshot = json.load(f)[0]
    snapshot_time = timestamp(snapshot["time"])
    max_behind = duration(os.environ.get("MAX_BEHIND", "24h"))
    ratio = float(os.environ.get("MAX_ISSUE_RATIO_DIFF", "0.1"))
    min_diff = int(os.environ.get("MAX_ISSUE_DIFF", "5"))
    chosen = [r for r in os.environ.get("REPOSITORIES", "").split() if r]

    wait_for_copy()
    failures = []
    live, copy = repositories(LIVE), repositories(COPY)
    print(f"Snapshot {snapshot['short_id']} of "
          f"{datetime.fromtimestamp(snapshot_time, timezone.utc).isoformat()}: "
          f"{len(copy)} repositories in the copy, {len(live)} live")

    for name, repo in sorted(live.items()):
        if name not in copy and timestamp(repo["created_at"]) < snapshot_time:
            failures.append(f"{name}: missing from the copy")

    for name in chosen or sorted(set(live) & set(copy)):
        if name not in live or name not in copy:
            if chosen:
                failures.append(f"{name}: not found (live: {name in live}, copy: {name in copy})")
            continue
        live_head, copy_head = main_head(LIVE, name), main_head(COPY, name)
        if live_head is None:
            continue
        if copy_head is None:
            failures.append(f"{name}: no main branch in the copy")
        elif copy_head[0] != live_head[0]:
            # The copy's head must be in the live history, and the commits the copy lacks must
            # be recent: committed at most MAX_BEHIND before the snapshot (a squash merge on the
            # forge is committed when it is merged).
            compare, _ = get(LIVE, f"/repos/{name}/compare/{copy_head[0]}...{live_head[0]}",
                             allow_404=True)
            if compare is None:
                failures.append(f"{name}: main of the copy ({copy_head[0][:12]}) is not in the "
                                "live history")
                continue
            dates = [timestamp(c["commit"]["committer"]["date"]) for c in compare["commits"]]
            oldest = min(dates, default=snapshot_time)
            behind = max(0.0, snapshot_time - oldest)
            state = "FAIL" if behind > max_behind else "ok"
            print(f"  {name}: main {copy_head[0][:12]}, {compare.get('total_commits', len(dates))} "
                  f"commits behind live {live_head[0][:12]}, the oldest committed "
                  f"{behind / 3600:.1f} h before the snapshot ({state})")
            if behind > max_behind:
                failures.append(f"{name}: main of the copy lacks commits made "
                                f"{behind / 3600:.1f} h before the snapshot")

    live_issues = copy_issues = 0
    for name in sorted(set(live) & set(copy)):
        for kind in ("issues", "pulls"):
            live_issues += count(LIVE, name, kind)
            copy_issues += count(COPY, name, kind)
    allowed = max(min_diff, int(live_issues * ratio))
    print(f"Issues and pull requests: {copy_issues} in the copy, {live_issues} live "
          f"(allowed difference {allowed})")
    if abs(live_issues - copy_issues) > allowed:
        failures.append(f"issues and pull requests: {copy_issues} in the copy, {live_issues} live")

    if failures:
        print("FAIL:\n  " + "\n  ".join(failures))
        sys.exit(1)
    print("OK: the restored copy matches the live forge")


if __name__ == "__main__":
    main()
