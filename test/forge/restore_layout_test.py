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

        # A dump taken while CI runs (docs/forge.md#restore): forgejo dump reads each table on its
        # own and leaves sqlite_sequence out, so the steps and output of task 3, created between the
        # read of action_task and theirs, are in the export without their task. Imported as is, the
        # next task takes id 3 again and its steps fail, as on a live forge after such a restore.
        # Run 3, created between the reads of action_run and action_run_job, left its job 4 too.
        busy = ("CREATE TABLE `action_run` (`id` INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, `title` TEXT NULL);\n"
                "CREATE TABLE `action_task` (`id` INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, `job_id` INTEGER NULL);\n"
                "CREATE TABLE `action_run_job` (`id` INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, `run_id` INTEGER NULL,"
                " `task_id` INTEGER NULL);\n"
                "CREATE TABLE `action_task_step` (`id` INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, `task_id` INTEGER NULL,"
                " `index` INTEGER NULL);\n"
                "CREATE UNIQUE INDEX `UQE_action_task_step_task_index` ON `action_task_step` (`task_id`,`index`);\n"
                "CREATE TABLE `action_task_output` (`id` INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, `task_id` INTEGER NULL,"
                " `output_key` TEXT NULL);\n"
                "CREATE UNIQUE INDEX `UQE_action_task_output_task_id_output_key` ON `action_task_output` (`task_id`,`output_key`);\n"
                "INSERT INTO `action_task` (`id`, `job_id`) VALUES (1, 1);\n"
                "INSERT INTO `action_task` (`id`, `job_id`) VALUES (2, 2);\n"
                "INSERT INTO `action_run` (`id`, `title`) VALUES (1, 'one');\n"
                "INSERT INTO `action_run` (`id`, `title`) VALUES (2, 'two');\n"
                "INSERT INTO `action_run_job` (`id`, `run_id`, `task_id`) VALUES (1, 1, 1);\n"
                "INSERT INTO `action_run_job` (`id`, `run_id`, `task_id`) VALUES (2, 2, 2);\n"
                "INSERT INTO `action_run_job` (`id`, `run_id`, `task_id`) VALUES (3, 2, 0);\n"
                "INSERT INTO `action_run_job` (`id`, `run_id`, `task_id`) VALUES (4, 3, 0);\n"
                "INSERT INTO `action_task_step` (`id`, `task_id`, `index`) VALUES (1, 1, 0);\n"
                "INSERT INTO `action_task_step` (`id`, `task_id`, `index`) VALUES (2, 2, 0);\n"
                "INSERT INTO `action_task_step` (`id`, `task_id`, `index`) VALUES (3, 3, 0);\n"
                "INSERT INTO `action_task_step` (`id`, `task_id`, `index`) VALUES (4, 3, 1);\n"
                "INSERT INTO `action_task_output` (`id`, `task_id`, `output_key`) VALUES (1, 3, 'digest');\n")

        def new_task(db):
            """What CreateTaskForRunner does: a task, then its steps, in one transaction."""
            con = sqlite3.connect(db)
            try:
                with con:
                    task = con.execute("INSERT INTO action_task (job_id) VALUES (3)").lastrowid
                    con.executemany("INSERT INTO action_task_step (task_id, `index`) VALUES (?, ?)",
                                    [(task, 0), (task, 1)])
                return task
            finally:
                con.close()

        as_is = os.path.join(tmp, "as-is.db")
        con = sqlite3.connect(as_is)
        con.executescript(busy)
        con.close()
        try:
            new_task(as_is)
            check(False, "the busy export does not reproduce the failure")
        except sqlite3.IntegrityError as error:
            check("action_task_step.task_id" in str(error), f"unexpected failure: {error}")
        make_dump(dump, {"forgejo-db.sql": busy})
        data = empty_dir()
        result = run(dump, data)
        check(result.returncode == 0, f"a dump taken while CI runs was refused: {result.stderr}")
        check("Deleted 2 rows of action_task_step whose action_task" in result.stdout
              and "Deleted 1 rows of action_task_output whose action_task" in result.stdout
              and "Deleted 1 rows of action_run_job whose action_run" in result.stdout, f"unexpected output: {result.stdout}")
        db = os.path.join(data, "forgejo.db")
        con = sqlite3.connect(db)
        left = [con.execute(f"SELECT count(*) FROM {t} WHERE task_id NOT IN (SELECT id FROM action_task)").fetchone()[0]
                for t in ("action_task_step", "action_task_output")]
        steps = con.execute("SELECT task_id, `index` FROM action_task_step ORDER BY id").fetchall()
        jobs = con.execute("SELECT id, run_id, task_id FROM action_run_job ORDER BY id").fetchall()
        new_run = con.execute("INSERT INTO action_run (title) VALUES ('new')").lastrowid
        con.commit()
        con.close()
        check(new_run == 4, f"the new run took id {new_run}, not one above the lost run 3")
        check(left == [0, 0], f"orphaned task rows left: {left}")
        check(steps == [(1, 0), (2, 0)] and jobs == [(1, 1, 1), (2, 2, 2), (3, 2, 0)], f"other rows changed: {steps} {jobs}")
        try:
            task = new_task(db)
        except sqlite3.IntegrityError as error:
            check(False, f"a new task still fails after the restore: {error}")
        check(task == 4, f"the new task took id {task}, not one above the lost task 3")

        # The same export without a missing task: nothing deleted, the ids go on as before.
        consistent = "".join(line + "\n" for line in busy.splitlines()
                             if "VALUES (3, 3, " not in line and "VALUES (4, 3, " not in line
                             and "VALUES (1, 3, 'digest')" not in line and "VALUES (4, 3, 0)" not in line)
        make_dump(dump, {"forgejo-db.sql": consistent})
        data = empty_dir()
        result = run(dump, data)
        check(result.returncode == 0 and "Deleted" not in result.stdout and "next id" not in result.stdout,
              f"a consistent export was changed: {result.stdout} {result.stderr}")
        check(new_task(os.path.join(data, "forgejo.db")) == 3, "a consistent export's next task id moved")

        # DB_SOURCE=raw: the dump's own database file is cleaned the same way.
        raw = os.path.join(tmp, "busy-raw.db")
        con = sqlite3.connect(raw)
        con.executescript(busy)
        con.close()
        with open(raw, "rb") as f:
            make_dump(dump, {"data/forgejo.db": None})
            with tarfile.open(dump, "a") as tar:
                content = f.read()
                info = tarfile.TarInfo("data/forgejo.db")
                info.size = len(content)
                tar.addfile(info, io.BytesIO(content))
        data = empty_dir()
        result = run(dump, data, env={"DB_SOURCE": "raw"})
        check(result.returncode == 0 and "Deleted 2 rows of action_task_step whose action_task" in result.stdout,
              f"DB_SOURCE=raw kept the orphaned rows: {result.stdout} {result.stderr}")
        check(new_task(os.path.join(data, "forgejo.db")) == 4, "DB_SOURCE=raw: the next task id is not above 3")

        # Without AUTOINCREMENT, the lost id cannot be kept from a new row: the layout says so.
        make_dump(dump, {"forgejo-db.sql": busy.replace(" AUTOINCREMENT", "")})
        result = run(dump, empty_dir())
        check(result.returncode == 0 and "warning: action_task names id 3" in result.stdout,
              f"no warning without AUTOINCREMENT: {result.stdout} {result.stderr}")

        # A member escaping the directory is refused.
        evil = empty_dir()
        make_dump(dump, {"data/../../escaped": "x"})
        check(run(dump, evil).returncode != 0, "a member escaping the directory was extracted")
        check(not os.path.exists(os.path.join(tmp, "escaped")), "a member escaped the directory")

    print("OK: restore layout")


if __name__ == "__main__":
    main()
