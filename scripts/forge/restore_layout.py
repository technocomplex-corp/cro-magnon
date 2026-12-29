#!/usr/bin/env python3
"""Lay a forgejo dump out as the content of Forgejo's volume (docs/forge.md#restore).

Usage: restore_layout.py <dump.tar> <empty-directory>

The directory becomes what Forgejo's volume holds, the volume Forgejo mounts on /data (chart of
the forgejo Application: APP_DATA_PATH=/data, repositories in /data/git/gitea-repositories, app.ini
in /data/gitea/conf/app.ini). The dump's members are mapped onto it in one pass:

  data/...         -> <directory>/...  (attachments, lfs, packages, avatars, ... included)
  repos/...        -> <directory>/git/gitea-repositories/...
  app.ini          -> <directory>/gitea/conf/app.ini
  forgejo-db.sql   -> imported into a new SQLite database at the path of app.ini

The SQLite file copied as is by the dump (data/forgejo.db) may have been read during a write, so
the database is rebuilt from the SQL export instead; DB_SOURCE=raw keeps the copied file, as a
fallback when the export does not import. Everything that can fail on a bad dump (a dump cut
short, without a database export, an export that does not import) fails before the directory
changes. scripts/forge/restore_in_cluster.py (the restore Job) runs it next to the volume, then
replaces the volume's content with the directory; scripts/forge/forge-volume.sh `from-dump` runs
it on the owner's machine. FORGEJO_DATA_ROOT (default /data) is for the tests.
"""

import os
import re
import shutil
import sqlite3
import sys
import tarfile
import tempfile

REPOS = "git/gitea-repositories"
# Where Forgejo mounts its volume, as the paths of its app.ini name it (the chart: /data).
DATA_ROOT = os.environ.get("FORGEJO_DATA_ROOT", "/data").rstrip("/")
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
        path = f"{DATA_ROOT}/forgejo.db"
    if not path.startswith(f"{DATA_ROOT}/"):
        sys.exit(f"error: database path {path} is outside {DATA_ROOT}")
    return os.path.join(data_dir, path[len(DATA_ROOT) + 1:])


def check_dump(dump):
    """The dump holds a database export and Forgejo's data: checked before anything is deleted.
    A forge without any repository has no `repos/` in its dump."""
    with tarfile.open(dump) as tar:
        names = {name.removeprefix("./").split("/", 1)[0] for name in tar.getnames()}
    missing = {"forgejo-db.sql", "data"} - names
    if missing:
        sys.exit(f"error: the dump has no {', '.join(sorted(missing))}: nothing was changed")


UNISTR_ESCAPE = re.compile(r"\\(\\|[0-9A-Fa-f]{4}|u[0-9A-Fa-f]{4}|\+[0-9A-Fa-f]{6}|U[0-9A-Fa-f]{8})")


def unistr(text):
    """SQLite's unistr() (3.50 and later), which the SQL export of Forgejo 17 uses for the
    characters it escapes: for an older SQLite, which lacks it."""
    if text is None:
        return None

    def char(match):
        code = match.group(1)
        if code == "\\":
            return "\\"
        return chr(int(code.lstrip("u+U"), 16))

    # UTF-16 surrogate pairs escaped one half at a time come back together.
    return UNISTR_ESCAPE.sub(char, text).encode("utf-16", "surrogatepass").decode("utf-16")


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
    if sqlite3.sqlite_version_info < (3, 50, 0):
        con.create_function("unistr", 1, unistr, deterministic=True)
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
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    dump, data_dir = sys.argv[1:]
    db_source = os.environ.get("DB_SOURCE", "sql")

    # Everything that can fail on a bad dump is checked before the directory changes.
    try:
        check_dump(dump)
    except (tarfile.TarError, EOFError, OSError) as error:
        sys.exit(f"error: {dump} is not a whole tar ({error}): nothing was changed")
    if os.listdir(data_dir):
        sys.exit(f"error: {data_dir} is not empty")
    work_dir = tempfile.mkdtemp(dir=os.path.dirname(os.path.abspath(dump)))
    # The extracted SQL export is plaintext: removed whatever happens.
    try:
        new_db = import_sql(dump, work_dir) if db_source == "sql" else None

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
    finally:
        shutil.rmtree(work_dir, ignore_errors=True)

    root = os.path.join(data_dir, REPOS)
    os.makedirs(root, exist_ok=True)
    repos = sum(1 for owner in os.listdir(root) if os.path.isdir(os.path.join(root, owner))
                for repo in os.listdir(os.path.join(root, owner)) if repo.endswith(".git"))
    print(f"Laid out: database with {tables} tables, {repos} repositories")


if __name__ == "__main__":
    main()
