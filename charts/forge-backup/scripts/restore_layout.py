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

--replace empties the data directory first: it is refused unless CONFIRM=restore-forge, and
Forgejo must be stopped.
"""

import os
import shutil
import sqlite3
import sys
import tarfile
import tempfile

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


def empty(directory):
    for entry in os.listdir(directory):
        full = os.path.join(directory, entry)
        if os.path.isdir(full) and not os.path.islink(full):
            shutil.rmtree(full)
        else:
            os.remove(full)


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if len(args) != 2:
        sys.exit(__doc__)
    dump, data_dir = args
    replace = "--replace" in sys.argv
    db_source = os.environ.get("DB_SOURCE", "sql")

    if replace:
        if os.environ.get("CONFIRM") != "restore-forge":
            sys.exit("error: --replace needs CONFIRM=restore-forge")
        print(f"Emptying {data_dir}")
        empty(data_dir)
    elif os.listdir(data_dir):
        sys.exit(f"error: {data_dir} is not empty (use --replace to restore over it)")

    sql_dir = tempfile.mkdtemp(dir=os.path.dirname(os.path.abspath(dump)))
    sql = os.path.join(sql_dir, "forgejo-db.sql")
    found_sql = False
    with tarfile.open(dump) as tar:
        for member in tar:
            if member.name.removeprefix("./") == "forgejo-db.sql":
                tar.extract(member.replace(name="forgejo-db.sql", deep=False), sql_dir,
                            filter="data")
                found_sql = True
                continue
            name = target_name(member.name)
            if name is None:
                continue
            if db_source == "sql" and name in DB_FILES:
                continue
            tar.extract(member.replace(name=name, deep=False), data_dir, filter="data")
    os.remove(dump)

    db = database_path(data_dir)
    if db_source == "sql":
        if not found_sql:
            sys.exit("error: the dump has no forgejo-db.sql")
        for suffix in ("", "-wal", "-shm", "-journal"):
            if os.path.exists(db + suffix):
                os.remove(db + suffix)
        os.makedirs(os.path.dirname(db), exist_ok=True)
        print(f"Importing forgejo-db.sql into {db}")
        con = sqlite3.connect(db)
        with open(sql, encoding="utf-8") as f:
            con.executescript(f.read())
        con.commit()
    else:
        print(f"DB_SOURCE={db_source}: keeping the database file of the dump")
        con = sqlite3.connect(db)
    result = con.execute("PRAGMA integrity_check").fetchone()[0]
    tables = con.execute("SELECT count(*) FROM sqlite_master WHERE type='table'").fetchone()[0]
    con.close()
    shutil.rmtree(sql_dir)
    if result != "ok":
        sys.exit(f"error: integrity check of {db}: {result}")
    if not os.path.isdir(os.path.join(data_dir, REPOS)):
        os.makedirs(os.path.join(data_dir, REPOS))
    root = os.path.join(data_dir, REPOS)
    repos = sum(1 for owner in os.listdir(root) if os.path.isdir(os.path.join(root, owner))
                for repo in os.listdir(os.path.join(root, owner)) if repo.endswith(".git"))
    print(f"Restored: database with {tables} tables, {repos} repositories")


if __name__ == "__main__":
    main()
