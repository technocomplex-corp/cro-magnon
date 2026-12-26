#!/usr/bin/env python3
"""Lay a forgejo dump out on a Forgejo data directory (docs/forge.md#restore).

Usage: restore_layout.py <dump.tar> <data-dir> [--replace]

The data directory is the volume Forgejo mounts on /data (chart of the forgejo Application:
APP_DATA_PATH=/data, repositories in /data/git/gitea-repositories, app.ini in
/data/gitea/conf/app.ini). The dump's members are mapped onto it in one pass:

  data/...         -> <data-dir>/...  (attachments, lfs, packages, avatars, ... included)
  repos/...        -> <data-dir>/git/gitea-repositories/...
  app.ini          -> <data-dir>/gitea/conf/app.ini
  forgejo-db.sql   -> imported into a new SQLite database at the path of app.ini

The SQLite file copied as is by the dump (data/forgejo.db) may have been read during a write, so
the database is rebuilt from the SQL export instead; DB_SOURCE=raw keeps the copied file, as a
fallback when the export does not import.

--replace empties the data directory first, once the dump is known to hold a database: it is
refused unless CONFIRM=restore-forge, and while a pod matches FORGEJO_POD_SELECTOR (a label
selector of Forgejo's pods, checked through the Kubernetes API with the pod's service account),
before the volume is emptied and again at the end.
"""

import json
import os
import shutil
import sqlite3
import ssl
import sys
import tarfile
import tempfile
import urllib.parse
import urllib.request

REPOS = "git/gitea-repositories"
APP_INI = "gitea/conf/app.ini"
DB_FILES = ("forgejo.db", "gitea.db")


def target_name(name):
    """Path of a dump member relative to the data directory, or None to skip it."""
    name = name.removeprefix("./")
    if name in ("data", "repos", ""):
        return None
    if name.startswith("data/"):
        return name[len("data/"):]
    if name.startswith("repos/"):
        return f"{REPOS}/{name[len('repos/'):]}"
    if name == "app.ini":
        return APP_INI
    return None  # forgejo-db.sql (handled apart), log/, custom/ (inside data/ in this layout)


def database_path(data_dir):
    """The SQLite path from the restored app.ini, mapped into data_dir."""
    path = None
    section = None
    ini = os.path.join(data_dir, APP_INI)
    if os.path.exists(ini):
        with open(ini, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line.startswith("[") and line.endswith("]"):
                    section = line[1:-1].strip().lower()
                elif section == "database" and "=" in line:
                    key, value = (part.strip() for part in line.split("=", 1))
                    if key.upper() == "PATH" and value:
                        path = value.strip("\"'`")
    if not path:
        path = "/data/forgejo.db"
    if not path.startswith("/data/"):
        sys.exit(f"error: database path {path} is outside /data")
    return os.path.join(data_dir, path[len("/data/"):])


def forgejo_pods():
    """Names of the live pods matching FORGEJO_POD_SELECTOR, through the Kubernetes API."""
    selector = os.environ.get("FORGEJO_POD_SELECTOR")
    if not selector:
        return []
    account = "/var/run/secrets/kubernetes.io/serviceaccount"
    with open(f"{account}/token", encoding="utf-8") as f:
        token = f.read().strip()
    with open(f"{account}/namespace", encoding="utf-8") as f:
        namespace = f.read().strip()
    host = os.environ["KUBERNETES_SERVICE_HOST"]
    port = os.environ.get("KUBERNETES_SERVICE_PORT", "443")
    url = (f"https://{host}:{port}/api/v1/namespaces/{namespace}/pods?"
           + urllib.parse.urlencode({"labelSelector": selector}))
    context = ssl.create_default_context(cafile=f"{account}/ca.crt")
    request = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})
    with urllib.request.urlopen(request, context=context, timeout=30) as response:
        pods = json.load(response)["items"]
    return [p["metadata"]["name"] for p in pods
            if p.get("status", {}).get("phase") not in ("Succeeded", "Failed")]


def check_forgejo_stopped(when):
    pods = forgejo_pods()
    if pods:
        sys.exit(f"error: Forgejo is running ({', '.join(pods)}) {when}: stop it, and keep Argo "
                 "CD from starting it again (turn off the automatic sync of its Application)")


def check_dump(dump):
    """The dump holds a database export and Forgejo's data: checked before anything is deleted.
    A forge without any repository has no `repos/` in its dump."""
    with tarfile.open(dump) as tar:
        names = {name.removeprefix("./").split("/", 1)[0] for name in tar.getnames()}
    missing = {"forgejo-db.sql", "data"} - names
    if missing:
        sys.exit(f"error: the dump has no {', '.join(sorted(missing))}: nothing was changed")


def empty(directory):
    # lost+found belongs to the filesystem (root-owned on ext4 volumes), not to Forgejo.
    for entry in (e for e in os.listdir(directory) if e != "lost+found"):
        full = os.path.join(directory, entry)
        if os.path.isdir(full) and not os.path.islink(full):
            shutil.rmtree(full)
        else:
            os.remove(full)


def import_sql(dump, work_dir):
    """Rebuilds the database from the dump's SQL export, in work_dir; returns its path."""
    with tarfile.open(dump) as tar:
        for member in tar:
            if member.name.removeprefix("./") == "forgejo-db.sql":
                tar.extract(member.replace(name="forgejo-db.sql", deep=False), work_dir,
                            filter="data")
                break
    sql, db = os.path.join(work_dir, "forgejo-db.sql"), os.path.join(work_dir, "forgejo.db")
    print("Importing forgejo-db.sql")
    con = sqlite3.connect(db)
    # In batches of complete statements, so that a large export never sits in memory at once.
    batch, size = [], 0
    with open(sql, encoding="utf-8") as f:
        statement = ""
        for line in f:
            statement += line
            if sqlite3.complete_statement(statement):
                batch.append(statement)
                size += len(statement)
                statement = ""
                if size > 8 << 20:
                    con.executescript("".join(batch))
                    batch, size = [], 0
        if statement.strip():
            batch.append(statement)
    if batch:
        con.executescript("".join(batch))
    con.commit()
    con.close()
    os.remove(sql)
    check_database(db)
    return db


def check_database(db):
    con = sqlite3.connect(db)
    result = con.execute("PRAGMA integrity_check").fetchone()[0]
    tables = con.execute("SELECT count(*) FROM sqlite_master WHERE type='table'").fetchone()[0]
    con.close()
    if result != "ok":
        sys.exit(f"error: integrity check of {db}: {result}")
    if tables == 0:
        sys.exit(f"error: the restored database {db} has no table")
    return tables


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if len(args) != 2:
        sys.exit(__doc__)
    dump, data_dir = args
    replace = "--replace" in sys.argv
    db_source = os.environ.get("DB_SOURCE", "sql")

    # Everything that can fail on a bad dump is checked before the data directory changes.
    check_dump(dump)
    if not replace and os.listdir(data_dir):
        sys.exit(f"error: {data_dir} is not empty (use --replace to restore over it)")
    if replace and os.environ.get("CONFIRM") != "restore-forge":
        sys.exit("error: --replace needs CONFIRM=restore-forge")
    work_dir = tempfile.mkdtemp(dir=os.path.dirname(os.path.abspath(dump)))
    new_db = import_sql(dump, work_dir) if db_source == "sql" else None

    if replace:
        check_forgejo_stopped("before the restore")
        print(f"Emptying {data_dir}")
        empty(data_dir)
    with tarfile.open(dump) as tar:
        for member in tar:
            name = target_name(member.name)
            if name is None:
                continue
            if new_db and name in DB_FILES:
                continue
            tar.extract(member.replace(name=name, deep=False), data_dir, filter="data")

    db = database_path(data_dir)
    if new_db:
        for suffix in ("", "-wal", "-shm", "-journal"):
            if os.path.exists(db + suffix):
                os.remove(db + suffix)
        os.makedirs(os.path.dirname(db), exist_ok=True)
        shutil.move(new_db, db)
    else:
        print(f"DB_SOURCE={db_source}: keeping the database file of the dump")
        if not os.path.isfile(db):
            sys.exit(f"error: the dump has no database file at {db}")
    tables = check_database(db)
    shutil.rmtree(work_dir)

    root = os.path.join(data_dir, REPOS)
    os.makedirs(root, exist_ok=True)
    repos = sum(1 for owner in os.listdir(root) if os.path.isdir(os.path.join(root, owner))
                for repo in os.listdir(os.path.join(root, owner)) if repo.endswith(".git"))
    if replace:
        check_forgejo_stopped("during the restore: the volume may be inconsistent, restore again")
    os.remove(dump)
    print(f"Restored: database with {tables} tables, {repos} repositories")


if __name__ == "__main__":
    main()
