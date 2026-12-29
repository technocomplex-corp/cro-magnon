#!/usr/bin/env python3
"""Unit tests of the copy before an upgrade (charts/backup/scripts/pre_upgrade.py), against a fake
Kubernetes API that runs K8up's side too: a Backup it is asked for succeeds or fails, and its
snapshot appears. Run by test/backup/check.sh; alone: python3 -I test/backup/pre_upgrade_test.py."""

import datetime
import os
import sys
import unittest
import urllib.parse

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


def pod(name="forgejo-1", phase="Running", annotated=True, labels=None, deleting=False):
    meta = {"name": name, "labels": labels if labels is not None else {"app.kubernetes.io/name": "forgejo"},
            "annotations": {"k8up.io/backupcommand": "forgejo dump --file -"} if annotated else {}}
    if deleting:
        meta["deletionTimestamp"] = "2026-12-28T09:59:00Z"
    return {"metadata": meta, "status": {"phase": phase}}


def selected(obj, query):
    """Whether the labels of obj match a selector of k=v parts (the only form these tests use)."""
    sel = urllib.parse.parse_qs(query).get("labelSelector", [""])[0]
    labels = obj["metadata"].get("labels") or {}
    return all(labels.get(k) == v for k, v in (p.split("=", 1) for p in sel.split(",") if p))


class FakeApi:
    """Objects by path; K8up's answer to a Backup: `outcome` (Succeeded, Failed, or None: never
    ends) with `message`, and `snapshots_after` new snapshots. The namespace's `pods` and `pvcs`:
    by default, Forgejo's pod, Running, with its backup command."""

    def __init__(self, objects, outcome="Succeeded", snapshots_after=1, paths=("/forgejo-forgejo.tar",), message="",
                 pods=None, pvcs=()):
        self.objects = dict(objects)
        self.outcome, self.snapshots_after, self.paths, self.message = outcome, snapshots_after, list(paths), message
        self.snaps = [{"spec": {"id": "0" * 64, "date": "2026-12-27T02:17:00Z", "paths": self.paths}}]
        self.pods = [pod()] if pods is None else list(pods)
        self.pvcs = list(pvcs)
        self.calls = []

    def request(self, method, path, body=None):
        self.calls.append((method, path))
        base, _, query = path.partition("?")
        if method == "GET" and base in (f"/api/v1/namespaces/{NS}/pods", f"/api/v1/namespaces/{NS}/persistentvolumeclaims"):
            items = self.pods if base.endswith("/pods") else self.pvcs
            return {"items": [o for o in items if selected(o, query)]}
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
                obj["status"] = {"conditions": [{"type": "Completed", "reason": self.outcome, "message": self.message}]}
                if self.outcome == "Succeeded" and not pre_upgrade.copied_nothing(self.message):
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

    def test_no_pod_to_back_up_blocks_the_upgrade(self):
        # No pod, a pod not Running, one being deleted, one without the backup command, one the
        # Schedule does not select: K8up would copy nothing.
        for pods in ([], [pod(phase="Pending")], [pod(deleting=True)], [pod(annotated=False)], [pod(labels={"app": "other"})]):
            api = FakeApi(recorded("15.0.14-rootless"), pods=pods)
            status, log = run(api)
            self.assertEqual(status, 1, log)
            self.assertIn("nothing for K8up to back up", log)
            self.assertNotIn(("POST", f"{K8UP}/backups"), api.calls, "no Backup is created")
            self.assertIn("app.kubernetes.io/name=forgejo", log, "the message names the selector")

    def test_waits_for_the_pod_being_replaced(self):
        api = FakeApi(recorded("15.0.14-rootless"), pods=[pod(deleting=True)])
        waits = []

        def sleep(_):
            # The old pod goes, the new one runs.
            waits.append(1)
            if len(waits) == 3:
                api.pods = [pod("forgejo-2")]

        lines = []
        status = pre_upgrade.run(api, env(), now=now, sleep=sleep, out=lines.append)
        self.assertEqual(status, 0, "\n".join(lines))
        self.assertIn("Waiting for a pod of forgejo/forgejo", "\n".join(lines))
        self.assertIn("To back up: pod/forgejo-2.", "\n".join(lines))

    def test_pod_wait_is_bounded(self):
        api = FakeApi(recorded("15.0.14-rootless"), pods=[])
        slept = []
        lines = []
        status = pre_upgrade.run(api, dict(env(), POD_WAIT_SECONDS="30"), now=now, sleep=slept.append, out=lines.append)
        self.assertEqual(status, 1)
        self.assertEqual(sum(slept), 30, "it waits POD_WAIT_SECONDS, not the copy's whole timeout")

    def test_an_annotated_volume_is_something_to_back_up(self):
        pvc = {"metadata": {"name": "data", "labels": {"app.kubernetes.io/name": "forgejo"},
                            "annotations": {"k8up.io/backup": "true"}}, "status": {"phase": "Bound"}}
        api = FakeApi(recorded("15.0.14-rootless"), pods=[], pvcs=[pvc])
        status, log = run(api)
        self.assertEqual(status, 0, log)
        self.assertIn("persistentvolumeclaim/data", log)

    def test_a_backup_that_copied_nothing_blocks_the_upgrade(self):
        api = FakeApi(recorded("15.0.14-rootless"), message="nothing to backup")
        status, log = run(api)
        self.assertEqual(status, 1, log)
        self.assertIn("copied nothing", log)
        self.assertNotIn(f"{CM}/forgejo-pre-upgrade", api.objects, "a copy of nothing is never recorded")

    def test_a_backup_that_copied_nothing_is_matched_loosely(self):
        api = FakeApi(recorded("15.0.14-rootless"), message="Nothing to back up.")
        status, log = run(api)
        self.assertEqual(status, 1, log)
        self.assertIn("copied nothing", log)

    def test_an_unknown_selector_operator_is_refused(self):
        with self.assertRaises(ValueError):
            pre_upgrade.selectors({"spec": {"labelSelectors": [{"matchExpressions": [{"key": "a", "operator": "in", "values": ["b"]}]}]}})

    def test_selectors_follow_k8up(self):
        b = {"spec": {"labelSelectors": [
            {"matchLabels": {"a": "1", "b": "2"}},
            {"matchExpressions": [{"key": "t", "operator": "In", "values": ["x", "y"]}, {"key": "u", "operator": "NotIn", "values": ["z"]},
                                  {"key": "v", "operator": "Exists"}, {"key": "w", "operator": "DoesNotExist"}]},
        ]}}
        self.assertEqual(pre_upgrade.selectors(b), ["a=1,b=2", "t in (x,y),u notin (z),v,!w"])
        self.assertEqual(pre_upgrade.selectors({"spec": {}}), [""], "no selector: the whole namespace, as K8up")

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
