#!/usr/bin/env python3
"""Tests of charts/forge-backup/scripts/restore_layout.py on a synthetic forgejo dump."""

import io
import os
import sqlite3
import subprocess
import sys
import tarfile
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCRIPT = os.path.join(ROOT, "charts", "forge-backup", "scripts", "restore_layout.py")
APP_INI = "APP_NAME = Forge\n\n[database]\nDB_TYPE = sqlite3\nPATH = /data/forgejo.db\n"
SQL = ("CREATE TABLE `repository` (`id` INTEGER PRIMARY KEY, `name` TEXT);\n"
       "INSERT INTO `repository` (`id`, `name`) VALUES (1, 'cro-magnon');\n")


def make_dump(path, extra=None):
    members = {
        "app.ini": APP_INI,
        "forgejo-db.sql": SQL,
        "data/forgejo.db": "not a consistent database",
        "data/gitea/conf/app.ini": APP_INI,
        "data/attachments/a/b/attachment": "attachment",
        "data/lfs/ab/cd/object": "lfs object",
        "repos/org/cro-magnon.git/HEAD": "ref: refs/heads/main\n",
        "log/forgejo.log": "log",
    }
    members.update(extra or {})
    with tarfile.open(path, "w") as tar:
        for name, content in members.items():
            if content is None:
                continue
            data = content.encode()
            info = tarfile.TarInfo(name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))


def run(dump, target, *args, env=None):
    return subprocess.run([sys.executable, SCRIPT, dump, target, *args], capture_output=True,
                          text=True, env={**os.environ, **(env or {})}, check=False)


def check(condition, message):
    if not condition:
        sys.exit(f"FAIL: {message}")


def main():
    with tempfile.TemporaryDirectory() as tmp:
        # A restore into an empty directory rebuilds the database from the SQL export.
        dump, data = os.path.join(tmp, "dump.tar"), os.path.join(tmp, "data")
        os.mkdir(data)
        make_dump(dump)
        result = run(dump, data)
        check(result.returncode == 0, f"restore failed: {result.stderr}")
        check(os.path.exists(os.path.join(data, "git/gitea-repositories/org/cro-magnon.git/HEAD")),
              "repositories not under git/gitea-repositories")
        check(os.path.exists(os.path.join(data, "gitea/conf/app.ini")), "app.ini not restored")
        check(os.path.exists(os.path.join(data, "attachments/a/b/attachment")),
              "attachments not restored")
        check(os.path.exists(os.path.join(data, "lfs/ab/cd/object")), "LFS not restored")
        check(not os.path.exists(os.path.join(data, "log")), "logs restored")
        names = sqlite3.connect(os.path.join(data, "forgejo.db")).execute(
            "SELECT name FROM repository").fetchall()
        check(names == [("cro-magnon",)], f"database not rebuilt from the SQL export: {names}")
        check(not os.path.exists(dump), "the dump is left behind")

        # A non-empty directory is refused without --replace, and --replace needs CONFIRM.
        make_dump(dump)
        check(run(dump, data).returncode != 0, "restore over a non-empty directory accepted")
        check(run(dump, data, "--replace").returncode != 0, "--replace accepted without CONFIRM")
        open(os.path.join(data, "stale"), "w").close()
        result = run(dump, data, "--replace", env={"CONFIRM": "restore-forge"})
        check(result.returncode == 0, f"--replace failed: {result.stderr}")
        check(not os.path.exists(os.path.join(data, "stale")), "--replace kept an old file")

        # DB_SOURCE=raw keeps the database file of the dump.
        raw = os.path.join(tmp, "raw.db")
        con = sqlite3.connect(raw)
        con.execute("CREATE TABLE repository (id INTEGER PRIMARY KEY, name TEXT)")
        con.execute("INSERT INTO repository VALUES (1, 'raw')")
        con.commit()
        con.close()
        with open(raw, "rb") as f:
            raw_content = f.read()
        with tarfile.open(dump, "w") as tar:
            for name, content in (("app.ini", APP_INI.encode()), ("forgejo-db.sql", SQL.encode()),
                                  ("data/forgejo.db", raw_content),
                                  ("repos/org/cro-magnon.git/HEAD", b"ref: refs/heads/main\n")):
                info = tarfile.TarInfo(name)
                info.size = len(content)
                tar.addfile(info, io.BytesIO(content))
        result = run(dump, data, "--replace", env={"CONFIRM": "restore-forge", "DB_SOURCE": "raw"})
        check(result.returncode == 0, f"DB_SOURCE=raw failed: {result.stderr}")
        names = sqlite3.connect(os.path.join(data, "forgejo.db")).execute(
            "SELECT name FROM repository").fetchall()
        check(names == [("raw",)], f"DB_SOURCE=raw did not keep the dump's database: {names}")

        # A dump without its database export changes nothing, even with --replace.
        incomplete = os.path.join(tmp, "incomplete.tar")
        with tarfile.open(incomplete, "w") as tar:
            for name in ("data/gitea/conf/app.ini", "repos/org/cro-magnon.git/HEAD"):
                info = tarfile.TarInfo(name)
                tar.addfile(info, io.BytesIO(b""))
        result = run(incomplete, data, "--replace", env={"CONFIRM": "restore-forge"})
        check(result.returncode != 0 and "forgejo-db.sql" in result.stderr,
              f"a dump without forgejo-db.sql was accepted: {result.stderr}")
        check(os.path.exists(os.path.join(data, "forgejo.db")), "the volume was emptied anyway")
        check(os.path.exists(incomplete), "the dump was deleted after a failure")

        # An export without any table fails the restore, before the volume changes.
        make_dump(dump, {"forgejo-db.sql": "-- empty\n"})
        result = run(dump, data, "--replace", env={"CONFIRM": "restore-forge"})
        check(result.returncode != 0 and "no table" in result.stderr,
              f"an empty database was accepted: {result.stderr}")
        check(os.path.exists(os.path.join(data, "forgejo.db")), "the volume was emptied anyway")

        # DB_SOURCE=raw without the database file fails instead of creating an empty one.
        make_dump(dump, {"data/forgejo.db": None})
        result = run(dump, data, "--replace", env={"CONFIRM": "restore-forge", "DB_SOURCE": "raw"})
        check(result.returncode != 0 and "no database file" in result.stderr,
              f"DB_SOURCE=raw without a database file was accepted: {result.stderr}")

        # A forge without any repository has no repos/ in its dump.
        make_dump(dump, {"repos/org/cro-magnon.git/HEAD": None})
        result = run(dump, data, "--replace", env={"CONFIRM": "restore-forge"})
        check(result.returncode == 0, f"a dump without repositories was refused: {result.stderr}")
        check("0 repositories" in result.stdout, f"unexpected output: {result.stdout}")

        # A member escaping the data directory is refused.
        evil = os.path.join(tmp, "evil")
        os.mkdir(evil)
        make_dump(dump, {"data/../../escaped": "x"})
        check(run(dump, evil).returncode != 0, "a member escaping the directory was extracted")
        check(not os.path.exists(os.path.join(tmp, "escaped")), "a member escaped the directory")

    print("OK: restore layout")


if __name__ == "__main__":
    main()
