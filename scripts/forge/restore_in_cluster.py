#!/usr/bin/env python3
"""The forge's restore of a snapshot of its K8up backup, inside the cluster (docs/forge.md#restore).

Usage: restore_in_cluster.py SNAPSHOT

scripts/forge/restore-snapshot.sh runs it in a one-off Job of Forgejo's namespace, while Forgejo is
stopped, so that nothing large crosses the owner's link to the cluster:

  1. the snapshot (an ID, or `latest`: the newest of the service) is found with restic, with a
     single path, the file K8up wrote from Forgejo's backup command (its dump);
  2. `restic dump` writes that file to the scratch directory (restic checks every blob it reads);
  3. restore_layout.py, next to this script, lays the dump out in the scratch directory as the
     volume's content (the database rebuilt from its SQL export); a dump cut short, without a
     database export, or one that does not import fails here;
  4. only then the volume's content is replaced: everything in it but lost+found is removed, the
     laid-out content moved in, and the number of entries checked.

Every failure before step 4 leaves the volume as it was. It prints `Replacing the volume's content`
before step 4: a failure after it leaves the volume partly replaced, and the restore must be run
again (Forgejo stays stopped).

Only the Python standard library, and restic. Environment: SERVICE (forgejo), NAMESPACE (the
snapshots' host), RESTIC (restic's binary), SCRATCH (an empty directory with room for the dump and
its layout), DATA (the volume, /data), and the repository's settings as K8up's Secret holds them:
S3_ENDPOINT, S3_BUCKET, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, RESTIC_PASSWORD.
"""

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys

KEEP = "lost+found"


class RestoreError(Exception):
    pass


def restic_env(env):
    endpoint, bucket = env.get("S3_ENDPOINT", "").rstrip("/"), env.get("S3_BUCKET", "")
    if not endpoint or not bucket:
        raise RestoreError("S3_ENDPOINT and S3_BUCKET are required (the Secret k8up-repo)")
    return {**env, "RESTIC_REPOSITORY": f"s3:{endpoint}/{bucket}"}


def find_snapshot(restic, env, snapshot, host, tag):
    """The one snapshot asked for, as restic lists it (id, time, paths, tags)."""
    args = [restic, "snapshots", "--json"]
    args += ["--host", host, "--tag", tag, "latest"] if snapshot == "latest" else [snapshot]
    out = subprocess.run(args, env=env, stdout=subprocess.PIPE, check=False)
    if out.returncode != 0:
        raise RestoreError(f"restic snapshots failed (exit {out.returncode}): the repository, or the snapshot {snapshot}")
    listed = json.loads(out.stdout or b"[]")
    if len(listed) != 1:
        raise RestoreError(f"snapshot {snapshot} of {host}/{tag}: {len(listed)} found, expected one")
    found = listed[0]
    # A snapshot given by its ID is the service's too: its host and its tag.
    if found.get("hostname") != host or tag not in (found.get("tags") or []):
        raise RestoreError(f"snapshot {found.get('id')} is of {found.get('hostname')} {found.get('tags')}, not of {host}/{tag}")
    if len(found.get("paths") or []) != 1:
        raise RestoreError(f"snapshot {found.get('id')} holds {found.get('paths')}: expected the one file of the backup command")
    return found


def dump(restic, env, snapshot_id, path, target):
    """restic dump of the file to target; returns its size and SHA-256."""
    digest, size = hashlib.sha256(), 0
    with open(target, "wb") as f:
        proc = subprocess.Popen([restic, "dump", snapshot_id, path], env=env, stdout=subprocess.PIPE)
        for chunk in iter(lambda: proc.stdout.read(1 << 20), b""):
            f.write(chunk)
            digest.update(chunk)
            size += len(chunk)
        if proc.wait() != 0:
            raise RestoreError(f"restic dump of {path} in snapshot {snapshot_id} failed (exit {proc.returncode})")
    return size, digest.hexdigest()


def entries(top):
    """Every entry under top, lost+found and what it holds left out."""
    count = 0
    for _, dirs, files in os.walk(top):
        if KEEP in dirs and _ == top:
            dirs.remove(KEEP)
        count += len(dirs) + len(files)
    return count


def replace_content(new, data):
    """Removes everything in data but lost+found, then moves the content of new into it."""
    for name in os.listdir(data):
        if name == KEEP:
            continue
        path = os.path.join(data, name)
        if os.path.isdir(path) and not os.path.islink(path):
            shutil.rmtree(path)
        else:
            os.unlink(path)
    for name in os.listdir(new):
        # Across file systems, a copy that keeps links and modes, then a delete.
        shutil.move(os.path.join(new, name), os.path.join(data, name))


def run(argv, env, out=lambda line: print(line, flush=True)):
    if len(argv) != 1 or not re.fullmatch(r"latest|[0-9a-f]{8,64}", argv[0]):
        raise RestoreError("usage: restore_in_cluster.py SNAPSHOT (an ID, or latest)")
    snapshot = argv[0]
    restic = env.get("RESTIC", "restic")
    service, host = env.get("SERVICE", "forgejo"), env.get("NAMESPACE", "forgejo")
    scratch, data = env.get("SCRATCH", "/scratch"), env.get("DATA", "/data")
    if not os.path.isdir(data):
        raise RestoreError(f"no volume at {data}")
    renv = restic_env(env)

    found = find_snapshot(restic, renv, snapshot, host, service)
    snapshot_id, path = found["id"], found["paths"][0]
    out(f"Snapshot {snapshot_id} ({found.get('time', '?')}, tags {','.join(found.get('tags') or [])}): {path}")

    target = os.path.join(scratch, "dump.tar")
    size, sha = dump(restic, renv, snapshot_id, path, target)
    out(f"Dumped {path}: {size} bytes, SHA-256 {sha}")

    new = os.path.join(scratch, "volume")
    if os.path.exists(new):
        shutil.rmtree(new)
    os.makedirs(new)
    layout = os.path.join(os.path.dirname(os.path.abspath(__file__)), "restore_layout.py")
    laid = subprocess.run([sys.executable, layout, target, new], env=env, check=False)
    if laid.returncode != 0:
        raise RestoreError("the dump does not lay out (above): the volume is unchanged")
    os.remove(target)
    expected = entries(new)
    out(f"Laid out: {expected} entries")

    out(f"Replacing the volume's content ({data}, {KEEP} kept)")
    replace_content(new, data)
    got = entries(data)
    if got != expected:
        raise RestoreError(f"the volume holds {got} entries, the layout {expected}: run the restore again")
    out(f"Done: the volume holds the snapshot {snapshot_id} ({got} entries).")
    return 0


def main():
    try:
        return run(sys.argv[1:], dict(os.environ))
    except (RestoreError, OSError, ValueError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
