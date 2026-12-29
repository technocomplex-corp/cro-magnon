#!/usr/bin/env python3
"""Tests of scripts/forge/restore_in_cluster.py (the restore Job's script) on a synthetic forgejo
dump, with a fake restic: the snapshot found, dumped, laid out, the volume replaced (lost+found
kept); every failure before the replacement leaves the volume as it was."""

import json
import os
import stat
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
SCRIPT = os.path.join(ROOT, "scripts", "forge", "restore_in_cluster.py")
sys.path.insert(0, HERE)
from restore_layout_test import make_dump  # noqa: E402

FAKE_RESTIC = """#!/usr/bin/env python3
import json, os, sys
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(" ".join(sys.argv[1:]) + " repo=" + os.environ.get("RESTIC_REPOSITORY", "") + "\\n")
if sys.argv[1] == "snapshots":
    if os.environ.get("FAKE_SNAPSHOTS_FAIL"):
        sys.exit(1)
    print(os.environ["FAKE_SNAPSHOTS"])
elif sys.argv[1] == "dump":
    with open(os.environ["FAKE_DUMP"], "rb") as f:
        sys.stdout.buffer.write(f.read())
    sys.exit(3 if os.environ.get("FAKE_DUMP_FAIL") else 0)
"""

SNAP = {"id": "e7ab60d6" + "0" * 56, "time": "2026-12-29T21:32:55Z", "paths": ["/forgejo-forgejo.tar"],
        "tags": ["forgejo", "manual"], "hostname": "forgejo"}


def check(condition, message):
    if not condition:
        sys.exit(f"FAIL: {message}")


def listing(data):
    out = []
    for top, dirs, files in os.walk(data):
        for name in sorted(dirs + files):
            path = os.path.join(top, name)
            out.append(os.path.relpath(path, data))
    return sorted(out)


def main():
    with tempfile.TemporaryDirectory() as tmp:
        restic = os.path.join(tmp, "restic")
        with open(restic, "w") as f:
            f.write(FAKE_RESTIC)
        os.chmod(restic, os.stat(restic).st_mode | stat.S_IEXEC)
        dump = os.path.join(tmp, "forgejo-forgejo.tar")
        make_dump(dump, {"data/packages/blob": "package"})
        log = os.path.join(tmp, "restic.log")
        count = iter(range(100))

        def volume():
            """A volume with old content and lost+found."""
            data = os.path.join(tmp, f"data{next(count)}")
            os.makedirs(os.path.join(data, "lost+found"))
            os.makedirs(os.path.join(data, "git", "gitea-repositories", "old", "gone.git"))
            for name, content in (("lost+found/inode", "kept"), ("forgejo.db", "newer"), (".hidden", "old")):
                with open(os.path.join(data, name), "w") as f:
                    f.write(content)
            os.symlink("git", os.path.join(data, "link"))
            return data

        def run(*args, data=None, **extra):
            scratch = os.path.join(tmp, f"scratch{next(count)}")
            os.mkdir(scratch)
            env = {**os.environ, "RESTIC": restic, "SCRATCH": scratch, "DATA": data, "SERVICE": "forgejo",
                   "NAMESPACE": "forgejo", "S3_ENDPOINT": "https://account.r2.example.com/", "S3_BUCKET": "bucket",
                   "FAKE_LOG": log, "FAKE_DUMP": dump, "FAKE_SNAPSHOTS": json.dumps([SNAP]),
                   "FORGEJO_DATA_ROOT": "/data", "PYTHONDONTWRITEBYTECODE": "1", **extra}
            open(log, "w").close()
            return subprocess.run([sys.executable, SCRIPT, *args], env=env, capture_output=True, text=True, check=False)

        # The restore: the snapshot found, dumped, laid out; the volume replaced, lost+found kept.
        data = volume()
        result = run(SNAP["id"][:8], data=data)
        check(result.returncode == 0, f"the restore failed: {result.stdout}{result.stderr}")
        got = listing(data)
        check("lost+found/inode" in got, "lost+found was not kept")
        check("git/gitea-repositories/org/cro-magnon.git/HEAD" in got, "the repositories are not restored")
        check("packages/blob" in got and "gitea/conf/app.ini" in got, "the data or app.ini is not restored")
        for old in (".hidden", "link", "git/gitea-repositories/old"):
            check(old not in got, f"the volume's old {old} is still there")
        with open(log) as f:
            calls = f.read().splitlines()
        check(calls[0].startswith(f"snapshots --json {SNAP['id'][:8]} repo=s3:https://account.r2.example.com/bucket"),
              f"restic is not asked for the snapshot in the repository of the Secret: {calls}")
        check(calls[1].startswith(f"dump {SNAP['id']} /forgejo-forgejo.tar"), f"restic dumps something else: {calls}")
        for line in ("Dumped /forgejo-forgejo.tar", "Replacing the volume's content", "Done: the volume holds the snapshot"):
            check(line in result.stdout, f"the log does not say {line!r}: {result.stdout}")
        check(not any(e.startswith("tmp") or e == "dump.tar" for e in os.listdir(os.path.dirname(dump))), "work files left")

        # latest: the newest snapshot of the service's host and tag.
        result = run("latest", data=volume())
        check(result.returncode == 0, f"latest failed: {result.stderr}")
        with open(log) as f:
            check(f.readline().startswith("snapshots --json --host forgejo --tag forgejo latest"), "latest is not the service's")

        # Every failure before the replacement leaves the volume as it was.
        cut = os.path.join(tmp, "cut.tar")
        with open(dump, "rb") as f, open(cut, "wb") as g:
            g.write(f.read()[:4000])
        cases = {
            "no snapshot": ({"FAKE_SNAPSHOTS": "[]"}, "0 found"),
            "two snapshots": ({"FAKE_SNAPSHOTS": json.dumps([SNAP, SNAP])}, "2 found"),
            "two paths": ({"FAKE_SNAPSHOTS": json.dumps([{**SNAP, "paths": ["/a", "/b"]}])}, "expected the one file"),
            "restic fails": ({"FAKE_SNAPSHOTS_FAIL": "1"}, "restic snapshots failed"),
            "dump fails": ({"FAKE_DUMP_FAIL": "1"}, "restic dump"),
            "dump cut short": ({"FAKE_DUMP": cut}, "does not lay out"),
            "no repository": ({"S3_BUCKET": ""}, "S3_BUCKET"),
            "another host": ({"FAKE_SNAPSHOTS": json.dumps([{**SNAP, "hostname": "grafana"}])}, "not of forgejo/forgejo"),
            "another service": ({"FAKE_SNAPSHOTS": json.dumps([{**SNAP, "tags": ["grafana"]}])}, "not of forgejo/forgejo"),
        }
        for name, (extra, message) in cases.items():
            data = volume()
            before = listing(data)
            result = run("latest", data=data, **extra)
            check(result.returncode != 0, f"{name}: the restore succeeded")
            check(message in result.stderr, f"{name}: refused for another reason: {result.stderr}")
            check("Replacing" not in result.stdout, f"{name}: the volume was touched")
            check(listing(data) == before, f"{name}: the volume changed")

        for bad in ("", "LATEST", "e7ab", "../x"):
            result = run(bad, data=volume())
            check(result.returncode != 0 and "usage" in result.stderr, f"a bad snapshot {bad!r} was accepted")

    print("    ok: restore_in_cluster.py: found, dumped, laid out, replaced (lost+found kept); refusals leave the volume")


if __name__ == "__main__":
    main()
