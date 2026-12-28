#!/usr/bin/env python3
"""Tests of scripts/forge/restore_layout.py on a synthetic forgejo dump."""

import io
import os
import sqlite3
import subprocess
import sys
import tarfile
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCRIPT = os.path.join(ROOT, "scripts", "forge", "restore_layout.py")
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


def names_in(data):
    return sqlite3.connect(os.path.join(data, "forgejo.db")).execute(
        "SELECT name FROM repository").fetchall()


def main():
    with tempfile.TemporaryDirectory() as tmp:
        count = iter(range(100))

        def empty_dir():
            path = os.path.join(tmp, f"data{next(count)}")
            os.mkdir(path)
            return path

        # A dump laid out on an empty directory, the database rebuilt from the SQL export.
        dump, data = os.path.join(tmp, "dump.tar"), empty_dir()
        make_dump(dump)
        result = run(dump, data)
        check(result.returncode == 0, f"layout failed: {result.stderr}")
        check(os.path.exists(os.path.join(data, "git/gitea-repositories/org/cro-magnon.git/HEAD")),
              "repositories not under git/gitea-repositories")
        check(os.path.exists(os.path.join(data, "gitea/conf/app.ini")), "app.ini not restored")
        check(os.path.exists(os.path.join(data, "attachments/a/b/attachment")),
              "attachments not restored")
        check(os.path.exists(os.path.join(data, "lfs/ab/cd/object")), "LFS not restored")
        check(not os.path.exists(os.path.join(data, "log")), "logs restored")
        check(names_in(data) == [("cro-magnon",)], f"database not rebuilt from the SQL export: {names_in(data)}")
        check(os.path.exists(dump), "the dump was deleted")

        # A directory that is not empty is refused.
        result = run(dump, data)
        check(result.returncode != 0 and "not empty" in result.stderr, "a non-empty directory was accepted")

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
        data = empty_dir()
        result = run(dump, data, env={"DB_SOURCE": "raw"})
        check(result.returncode == 0, f"DB_SOURCE=raw failed: {result.stderr}")
        check(names_in(data) == [("raw",)], f"DB_SOURCE=raw did not keep the dump's database: {names_in(data)}")

        # A dump without its database export changes nothing.
        incomplete = os.path.join(tmp, "incomplete.tar")
        with tarfile.open(incomplete, "w") as tar:
            for name in ("data/gitea/conf/app.ini", "repos/org/cro-magnon.git/HEAD"):
                tar.addfile(tarfile.TarInfo(name), io.BytesIO(b""))
        data = empty_dir()
        result = run(incomplete, data)
        check(result.returncode != 0 and "forgejo-db.sql" in result.stderr,
              f"a dump without forgejo-db.sql was accepted: {result.stderr}")
        check(not os.listdir(data), "the directory changed anyway")

        # A dump cut short (Forgejo stopped during the backup) changes nothing.
        make_dump(dump, {"data/packages/blob": "x" * 50000})
        cut = os.path.join(tmp, "cut.tar")
        with open(dump, "rb") as f, open(cut, "wb") as g:
            g.write(f.read()[:30000])
        result = run(cut, data)
        check(result.returncode != 0 and "not a whole tar" in result.stderr,
              f"a dump cut short was accepted: {result.stderr}")
        check(not os.listdir(data), "the directory changed anyway")

        # An export without any table fails, before the directory changes.
        make_dump(dump, {"forgejo-db.sql": "-- empty\n"})
        result = run(dump, data)
        check(result.returncode != 0 and "no table" in result.stderr,
              f"an empty database was accepted: {result.stderr}")
        check(not os.listdir(data), "the directory changed anyway")
        # The extracted SQL export (plaintext) does not stay next to the dump after a failure.
        left = [e for e in os.listdir(tmp) if e.startswith("tmp")]
        check(not left, f"a failed layout leaves {left} next to the dump")

        # DB_SOURCE=raw without the database file fails instead of creating an empty one.
        make_dump(dump, {"data/forgejo.db": None})
        result = run(dump, empty_dir(), env={"DB_SOURCE": "raw"})
        check(result.returncode != 0 and "no database file" in result.stderr,
              f"DB_SOURCE=raw without a database file was accepted: {result.stderr}")

        # A forge without any repository has no repos/ in its dump.
        make_dump(dump, {"repos/org/cro-magnon.git/HEAD": None})
        result = run(dump, empty_dir())
        check(result.returncode == 0, f"a dump without repositories was refused: {result.stderr}")
        check("0 repositories" in result.stdout, f"unexpected output: {result.stdout}")

        # The export of Forgejo 17 escapes characters with SQLite's unistr() (3.50 and later): the
        # import supplies it to an older SQLite, and gives the same text either way.
        escaped = ("CREATE TABLE `repository` (`id` INTEGER PRIMARY KEY, `name` TEXT);\n"
                   "INSERT INTO `repository` (`id`, `name`) VALUES "
                   "(1, unistr('caf\\00e9\\000ad\\\\x\\+01F600'));\n")
        make_dump(dump, {"forgejo-db.sql": escaped})
        data = empty_dir()
        result = run(dump, data)
        check(result.returncode == 0, f"an export with unistr() was refused: {result.stderr}")
        check(names_in(data) == [("caf\u00e9\nd\\x\U0001F600",)], f"unistr() gave {names_in(data)}")

        # A member escaping the directory is refused.
        evil = empty_dir()
        make_dump(dump, {"data/../../escaped": "x"})
        check(run(dump, evil).returncode != 0, "a member escaping the directory was extracted")
        check(not os.path.exists(os.path.join(tmp, "escaped")), "a member escaped the directory")

    print("OK: restore layout")


if __name__ == "__main__":
    main()
