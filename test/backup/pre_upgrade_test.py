#!/usr/bin/env python3
"""Unit tests of the copy before an upgrade (charts/backup/scripts/pre_upgrade.py), against a fake
Kubernetes API that runs K8up's side too: a Backup it is asked for succeeds or fails, and its
snapshot appears. Run by test/backup/check.sh; alone: python3 -I test/backup/pre_upgrade_test.py."""

import datetime
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "charts", "backup", "scripts"))
import pre_upgrade  # noqa: E402

NS = "forgejo"
CM = f"/api/v1/namespaces/{NS}/configmaps"
K8UP = f"/apis/k8up.io/v1/namespaces/{NS}"
SCHEDULE = {
    "spec": {
        "backend": {"s3": {"bucketSecretKey": "S3_BUCKET"}, "repoPasswordSecretRef": {"name": "k8up-repo", "key": "RESTIC_PASSWORD"}},
        "podConfigRef": {"name": "forgejo-backup"},
        "backup": {
            "schedule": "17 2 * * *",
            "activeDeadlineSeconds": 10800,
            "tags": ["forgejo", "scheduled"],
            "labelSelectors": [{"matchLabels": {"app.kubernetes.io/name": "forgejo"}}],
        },
    }
}


class FakeApi:
    """Objects by path; K8up's answer to a Backup: `outcome` (Succeeded, Failed, or None: never
    ends), and `snapshots_after` new snapshots."""

    def __init__(self, objects, outcome="Succeeded", snapshots_after=1, paths=("/forgejo-forgejo.tar",)):
        self.objects = dict(objects)
        self.outcome, self.snapshots_after, self.paths = outcome, snapshots_after, list(paths)
        self.snaps = [{"spec": {"id": "0" * 64, "date": "2026-12-27T02:17:00Z", "paths": self.paths}}]
        self.calls = []

    def request(self, method, path, body=None):
        self.calls.append((method, path))
        if method == "GET" and path == f"{K8UP}/snapshots":
            return {"items": list(self.snaps)}
        if method == "GET" and path == f"{K8UP}/backups":
            return {"items": [o for k, o in self.objects.items() if k.startswith(path + "/")]}
        if method == "GET":
            return self.objects.get(path)
        if method == "POST" and path == f"{K8UP}/backups":
            name = body["metadata"]["name"]
            obj = dict(body)
            if self.outcome:
                obj["status"] = {"conditions": [{"type": "Completed", "reason": self.outcome}]}
                if self.outcome == "Succeeded":
                    for i in range(self.snapshots_after):
                        self.snaps.append({"spec": {"id": f"{i + 1}" * 64, "date": "2026-12-28T10:00:05Z", "paths": self.paths}})
            self.objects[f"{path}/{name}"] = obj
            self.created = body
            return obj
        if method == "POST":
            self.objects[f"{path}/{body['metadata']['name']}"] = body
            return body
        if method == "PUT":
            self.objects[path] = body
            return body
        if method == "DELETE":
            self.objects.pop(path, None)
            return {}
        raise AssertionError(f"unexpected {method} {path}")


def env(version="17.0.5-rootless"):
    return {"SERVICE": "forgejo", "NAMESPACE": NS, "VERSION": version, "TIMEOUT_SECONDS": "60"}


def recorded(version):
    return {f"{CM}/forgejo-data-version": {"data": {"version": version}}, f"{K8UP}/schedules/forgejo": SCHEDULE}


def now():
    return datetime.datetime(2026, 12, 28, 10, 0, 0, tzinfo=datetime.timezone.utc)


def run(api, version="17.0.5-rootless"):
    lines = []
    status = pre_upgrade.run(api, env(version), now=now, sleep=lambda s: None, out=lines.append)
    return status, "\n".join(lines)


class PreUpgrade(unittest.TestCase):
    def test_same_version_takes_no_copy(self):
        api = FakeApi(recorded("17.0.5-rootless"))
        status, log = run(api)
        self.assertEqual(status, 0)
        self.assertIn("unchanged: no copy", log)
        self.assertFalse([c for c in api.calls if c[0] != "GET"], "a sync without a version change changes nothing")

    def test_no_record_takes_no_copy(self):
        api = FakeApi({f"{K8UP}/schedules/forgejo": SCHEDULE})
        status, log = run(api)
        self.assertEqual(status, 0)
        self.assertIn("no copy", log)
        self.assertFalse([c for c in api.calls if c[0] != "GET"])

    def test_version_change_takes_a_copy_and_records_it(self):
        api = FakeApi(recorded("15.0.14-rootless"))
        status, log = run(api)
        self.assertEqual(status, 0, log)
        b = api.created
        self.assertEqual(b["kind"], "Backup")
        self.assertEqual(b["metadata"]["name"], "forgejo-pre-upgrade-20261228-100000")
        self.assertEqual(b["metadata"]["labels"], {"k8up.io/schedule-name": "forgejo"})
        self.assertEqual(
            b["spec"]["tags"],
            sorted(["forgejo", "pre-upgrade", "forgejo-15.0.14-rootless", "upgrade-to-17.0.5-rootless", "forgejo-pre-upgrade-20261228-100000"]),
        )
        self.assertNotIn("scheduled", b["spec"]["tags"], "the Schedule's prune would forget the copy")
        self.assertNotIn("schedule", b["spec"])
        self.assertEqual(b["spec"]["backend"], SCHEDULE["spec"]["backend"])
        self.assertEqual(b["spec"]["podConfigRef"], {"name": "forgejo-backup"})
        self.assertEqual(b["spec"]["labelSelectors"], SCHEDULE["spec"]["backup"]["labelSelectors"])
        rec = api.objects[f"{CM}/forgejo-pre-upgrade"]["data"]
        self.assertEqual(rec["from"], "15.0.14-rootless")
        self.assertEqual(rec["to"], "17.0.5-rootless")
        self.assertEqual(rec["snapshot"], "1" * 64)
        self.assertEqual(rec["snapshotDate"], "2026-12-28T10:00:05Z")
        self.assertEqual(rec["takenAt"], "2026-12-28T10:00:00Z")
        self.assertEqual(rec["backup"], "forgejo-pre-upgrade-20261228-100000")

    def test_a_second_upgrade_replaces_the_record(self):
        objects = recorded("17.0.5-rootless")
        objects[f"{CM}/forgejo-pre-upgrade"] = {"data": {"from": "15.0.14-rootless", "to": "17.0.5-rootless"}}
        api = FakeApi(objects)
        status, log = run(api, "18.0.0-rootless")
        self.assertEqual(status, 0, log)
        self.assertIn(("PUT", f"{CM}/forgejo-pre-upgrade"), api.calls)
        self.assertEqual(api.objects[f"{CM}/forgejo-pre-upgrade"]["data"]["from"], "17.0.5-rootless")

    def test_failed_copy_blocks_the_upgrade(self):
        api = FakeApi(recorded("15.0.14-rootless"), outcome="Failed")
        status, log = run(api)
        self.assertEqual(status, 1)
        self.assertIn("the upgrade is not applied", log)
        self.assertNotIn(f"{CM}/forgejo-pre-upgrade", api.objects, "a failed copy is never recorded")

    def test_copy_that_never_ends_blocks_the_upgrade(self):
        api = FakeApi(recorded("15.0.14-rootless"), outcome=None)
        # TIMEOUT_SECONDS 0: the deadline is reached at once.
        lines = []
        status = pre_upgrade.run(api, dict(env(), TIMEOUT_SECONDS="0"), now=now, sleep=lambda s: None, out=lines.append)
        self.assertEqual(status, 1)
        self.assertIn("did not end", "\n".join(lines))

    def test_copy_without_its_snapshot_blocks_the_upgrade(self):
        for api in (FakeApi(recorded("15.0.14-rootless"), snapshots_after=0), FakeApi(recorded("15.0.14-rootless"), snapshots_after=2),
                    FakeApi(recorded("15.0.14-rootless"), paths=())):
            status, log = run(api)
            self.assertEqual(status, 1, log)
            self.assertNotIn(f"{CM}/forgejo-pre-upgrade", api.objects)

    def test_no_schedule_blocks_the_upgrade(self):
        api = FakeApi({f"{CM}/forgejo-data-version": {"data": {"version": "15.0.14-rootless"}}})
        status, log = run(api)
        self.assertEqual(status, 1)
        self.assertIn("no K8up Schedule", log)

    def test_the_version_rolled_back_from_is_refused(self):
        objects = recorded("15.0.14-rootless")
        objects[f"{CM}/forgejo-rollback"] = {"data": {"rolledBackFrom": "17.0.5-rootless", "to": "15.0.14-rootless", "at": "2026-12-28T12:00:00Z"}}
        api = FakeApi(objects)
        status, log = run(api)
        self.assertEqual(status, 1)
        self.assertIn("rolled back from 17.0.5-rootless", log)
        self.assertFalse([c for c in api.calls if c[0] != "GET"], "nothing is copied nor applied")
        # Another version: copied, and the mark removed.
        next_version = "17.0.6-rootless"
        status, log = run(api, next_version)
        self.assertEqual(status, 0, log)
        self.assertNotIn(f"{CM}/forgejo-rollback", api.objects)

    def test_waits_for_a_running_backup_and_ignores_a_late_old_snapshot(self):
        objects = recorded("15.0.14-rootless")
        objects[f"{K8UP}/backups/forgejo-nightly"] = {"metadata": {"name": "forgejo-nightly"}, "status": {"conditions": []}}
        api = FakeApi(objects)
        waits = []

        def sleep(_):
            # The nightly Backup ends, and its Snapshot, of 02:17, is listed late, after the copy's.
            waits.append(1)
            if len(waits) == 2:
                api.objects[f"{K8UP}/backups/forgejo-nightly"]["status"] = {"conditions": [{"type": "Completed", "reason": "Succeeded"}]}
                api.snaps.append({"spec": {"id": "c" * 64, "date": "2026-12-28T02:17:00Z", "paths": api.paths}})

        lines = []
        status = pre_upgrade.run(api, env(), now=now, sleep=sleep, out=lines.append)
        self.assertEqual(status, 0, "\n".join(lines))
        self.assertIn("Waiting for the Backup(s) forgejo-nightly", "\n".join(lines))
        # The copy is created once the nightly Backup has ended.
        self.assertEqual(len(waits), 2)
        self.assertEqual([c for c in api.calls if c[0] == "POST"][0], ("POST", f"{K8UP}/backups"))
        self.assertEqual(api.objects[f"{CM}/forgejo-pre-upgrade"]["data"]["snapshot"], "1" * 64)

    def test_backup_names_fit_k8up(self):
        api = FakeApi({f"{CM}/{'s' * 40}-data-version": {"data": {"version": "1"}}, f"{K8UP}/schedules/{'s' * 40}": SCHEDULE})
        lines = []
        pre_upgrade.run(api, dict(env("2"), SERVICE="s" * 40), now=now, sleep=lambda s: None, out=lines.append)
        self.assertLessEqual(len("backup-" + api.created["metadata"]["name"]), 63)

    def test_tags_are_restic_tags(self):
        self.assertEqual(pre_upgrade.tag("forgejo-17.0.5-rootless 17.3.5"), "forgejo-17.0.5-rootless_17.3.5")
        self.assertEqual(pre_upgrade.tag("a/b+c"), "a_b_c")


if __name__ == "__main__":
    unittest.main(verbosity=1)
