#!/usr/bin/env python3
"""The copy before an upgrade of a stateful service (docs/backup.md#the-copy-before-an-upgrade).

Argo CD runs it as a PreSync hook of the service's Application, before it applies anything of a
sync. It compares the version being applied (VERSION, rendered from the service's values) with
the version of the service's data (the ConfigMap <service>-data-version, which the same sync
applies afterwards, before the service's workloads):

- the same, or no record yet (the service's first sync with its backup on): no copy, the sync goes on;
- different: an upgrade. It creates a K8up Backup from the service's Schedule, tagged
  `pre-upgrade`, `<service>-<old version>` and `upgrade-to-<new version>`, waits until it ends and
  records the snapshot in the ConfigMap <service>-pre-upgrade, which `technocomplex rollback`
  reads. If the copy fails, it exits non-zero: the sync fails before anything is applied, the
  running version keeps running, and the alert PreUpgradeCopyFailed fires on the failed Job;
- the version a rollback came back from (ConfigMap <service>-rollback), while Git was not
  reverted: refused, the same way.

Before it creates the Backup, it waits (POD_WAIT_SECONDS, 300 by default) for something K8up can
back up: a Running pod with a backup command, or a Bound volume annotated for backup, among those
the Schedule's labelSelectors select. Without one, K8up would mark the Backup Succeeded with the
message `nothing to backup` and write no snapshot; such a Backup fails the copy too.

Only the Python standard library: it talks to the Kubernetes API with the pod's service account.
Environment: SERVICE, NAMESPACE, VERSION, TIMEOUT_SECONDS (how long the Backup may take),
POD_WAIT_SECONDS.
"""

import datetime
import json
import os
import re
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

SA = "/var/run/secrets/kubernetes.io/serviceaccount"
K8UP = "/apis/k8up.io/v1/namespaces/{ns}"


class ApiError(Exception):
    pass


class Api:
    """The Kubernetes API, from inside a pod."""

    def __init__(self):
        host = os.environ.get("KUBERNETES_SERVICE_HOST", "kubernetes.default.svc")
        port = os.environ.get("KUBERNETES_SERVICE_PORT", "443")
        self.base = f"https://{host}:{port}"
        with open(f"{SA}/token", encoding="utf-8") as f:
            self.token = f.read().strip()
        self.ctx = ssl.create_default_context(cafile=f"{SA}/ca.crt")

    def request(self, method, path, body=None):
        """Returns the decoded JSON answer, or None for 404."""
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(self.base + path, data=data, method=method)
        req.add_header("Authorization", f"Bearer {self.token}")
        req.add_header("Accept", "application/json")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(req, context=self.ctx, timeout=60) as resp:
                return json.loads(resp.read() or b"{}")
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return None
            raise ApiError(f"{method} {path}: {e.code} {e.read()[:300]!r}") from e


def tag(value):
    """A restic tag: letters, digits, '.', '_' and '-'."""
    return re.sub(r"[^A-Za-z0-9._-]", "_", value)


def utc_now():
    return datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)


def iso(t):
    return t.strftime("%Y-%m-%dT%H:%M:%SZ")


def configmap_data(api, ns, name):
    cm = api.request("GET", f"/api/v1/namespaces/{ns}/configmaps/{name}")
    return None if cm is None else (cm.get("data") or {})


def backup_from_schedule(schedule, name, ns, service, tags):
    """The Backup backup-now.sh would create: the Schedule's backup settings without their timing,
    its repository and pod configuration, its label, and the tags (`scheduled` left out, so that
    the Schedule's prune keeps the snapshot)."""
    spec = schedule.get("spec") or {}
    b = dict(spec.get("backup") or {})
    for key in ("schedule", "concurrentRunsAllowed"):
        b.pop(key, None)
    for key in ("backend", "podConfigRef", "podSecurityContext"):
        if b.get(key) is None and spec.get(key) is not None:
            b[key] = spec[key]
    if b.get("backend") is None:
        raise ApiError(f"the Schedule {ns}/{service} has no backend")
    own = [t for t in (b.get("tags") or []) if t != "scheduled"]
    b["tags"] = sorted(set(own + tags + [name]))
    return {
        "apiVersion": "k8up.io/v1",
        "kind": "Backup",
        "metadata": {"name": name, "namespace": ns, "labels": {"k8up.io/schedule-name": service}},
        "spec": b,
    }


def snapshots(api, ns):
    got = api.request("GET", K8UP.format(ns=ns) + "/snapshots") or {}
    return {(s.get("spec") or {}).get("id"): s.get("spec") or {} for s in got.get("items") or []}


def completed(backup):
    for c in ((backup or {}).get("status") or {}).get("conditions") or []:
        if c.get("type") == "Completed" and c.get("reason") in ("Succeeded", "Failed"):
            return c["reason"]
    return None


# K8up's message on a Backup it ended without any job (2.16: "nothing to backup",
# operator/backupcontroller/executor.go): it found nothing to back up, restic never ran. Matched
# loosely, in case a later K8up words it a little differently.
NOTHING = "nothing to backup"


def copied_nothing(message):
    return "nothing to back" in (message or "").lower()


def completed_message(backup):
    for c in ((backup or {}).get("status") or {}).get("conditions") or []:
        if c.get("type") == "Completed":
            return c.get("message") or ""
    return ""


def selectors(backup):
    """The Backup's labelSelectors as label selector strings of the API: K8up takes the pods and
    volumes any of them selects, or all of the namespace's without any (the empty string)."""
    out = []
    for sel in (backup.get("spec") or {}).get("labelSelectors") or [{}]:
        parts = [f"{k}={v}" for k, v in (sel.get("matchLabels") or {}).items()]
        for e in sel.get("matchExpressions") or []:
            op, key, values = e.get("operator"), e.get("key"), ",".join(e.get("values") or [])
            forms = {"In": f"{key} in ({values})", "NotIn": f"{key} notin ({values})", "Exists": key, "DoesNotExist": f"!{key}"}
            if op not in forms:
                raise ValueError(f"the Schedule's labelSelectors: unknown operator {op!r} of {key!r}")
            parts.append(forms[op])
        out.append(",".join(parts))
    return out


def backup_targets(api, ns, backup):
    """What K8up would back up now: a Running pod (not being deleted) with a backup command, or a
    Bound volume annotated `k8up.io/backup: "true"`, among those the Backup's selectors select."""
    found = set()
    for sel in selectors(backup):
        query = "?labelSelector=" + urllib.parse.quote(sel) if sel else ""
        for pod in (api.request("GET", f"/api/v1/namespaces/{ns}/pods{query}") or {}).get("items") or []:
            meta = pod.get("metadata") or {}
            if ((pod.get("status") or {}).get("phase") == "Running" and not meta.get("deletionTimestamp")
                    and "k8up.io/backupcommand" in (meta.get("annotations") or {})):
                found.add("pod/" + meta["name"])
        for pvc in (api.request("GET", f"/api/v1/namespaces/{ns}/persistentvolumeclaims{query}") or {}).get("items") or []:
            meta = pvc.get("metadata") or {}
            if (pvc.get("status") or {}).get("phase") == "Bound" and (meta.get("annotations") or {}).get("k8up.io/backup") == "true":
                found.add("persistentvolumeclaim/" + meta["name"])
    return sorted(found)


def run(api, env, now=utc_now, sleep=time.sleep, out=print):
    service, ns, version = env["SERVICE"], env["NAMESPACE"], env["VERSION"]
    timeout = int(env.get("TIMEOUT_SECONDS") or 10800)
    pod_wait = int(env.get("POD_WAIT_SECONDS") or 300)
    record = configmap_data(api, ns, f"{service}-data-version")
    data_version = (record or {}).get("version")
    if not data_version:
        out(f"{service}: no record of its data's version yet (its first sync with the copy before an upgrade): no copy.")
        return 0
    if data_version == version:
        out(f"{service}: version {version}, unchanged: no copy.")
        return 0
    rollback = configmap_data(api, ns, f"{service}-rollback")
    if rollback and rollback.get("rolledBackFrom") == version:
        out(
            f"error: {service} was rolled back from {version} to {rollback.get('to')} on {rollback.get('at')}, and this "
            f"sync would apply {version} again on the restored data. Revert the version in Git (docs/backup.md#rollback); "
            f"to upgrade to {version} again on purpose, delete the mark first: "
            f"kubectl -n {ns} delete configmap {service}-rollback"
        )
        return 1
    out(f"{service}: an upgrade from {data_version} to {version}: a copy of its data first.")
    schedule = api.request("GET", K8UP.format(ns=ns) + f"/schedules/{service}")
    if schedule is None:
        out(f"error: no K8up Schedule {ns}/{service}: the copy cannot be taken, the upgrade is not applied.")
        return 1
    started = now()
    # K8up names its Job backup-<name> and labels it backup_<name>: 63 characters at most.
    name = f"{service[:24]}-pre-upgrade-{started.strftime('%Y%m%d-%H%M%S')}"
    tags = ["pre-upgrade", tag(f"{service}-{data_version}"), tag(f"upgrade-to-{version}")]
    backup = backup_from_schedule(schedule, name, ns, service, tags)
    deadline = time.monotonic() + timeout
    # Another Backup of the service still running (the nightly one) would end next to this one,
    # and its snapshot could not be told apart from the copy's: wait for it first. While the copy
    # runs, K8up does not start another backup of the Schedule (its label, concurrentRunsAllowed).
    while time.monotonic() < deadline:
        running = [b["metadata"]["name"] for b in (api.request("GET", K8UP.format(ns=ns) + "/backups") or {}).get("items") or []
                   if not completed(b)]
        if not running:
            break
        out(f"Waiting for the Backup(s) {', '.join(running)} to end first.")
        sleep(10)
    # Something to back up: the service's pod may be restarting (a Deployment with the Recreate
    # strategy has no Running pod for a while), and K8up would then copy nothing.
    targets = backup_targets(api, ns, backup)
    waited = 0
    while not targets and waited < pod_wait:
        out(f"Waiting for a pod of {ns}/{service} to back up (its pod may be restarting).")
        sleep(5)
        waited += 5
        targets = backup_targets(api, ns, backup)
    if not targets:
        out(
            f"error: nothing for K8up to back up in {ns}: no Running pod with the annotation k8up.io/backupcommand "
            f"(and no Bound volume annotated k8up.io/backup) matches the Schedule's labelSelectors "
            f"({'; '.join(selectors(backup))}), after {pod_wait}s. The copy is not taken, the upgrade is not applied, "
            f"{data_version} keeps running; once {service}'s pod runs, sync {service} again."
        )
        return 1
    out(f"To back up: {', '.join(targets)}.")
    before = set(snapshots(api, ns))
    api.request("POST", K8UP.format(ns=ns) + "/backups", backup)
    out(f"Backup {ns}/{name} created (tags: {','.join(backup['spec']['tags'])}); waiting up to {timeout}s.")
    reason = None
    message = ""
    while time.monotonic() < deadline:
        got = api.request("GET", K8UP.format(ns=ns) + f"/backups/{name}")
        reason = completed(got)
        if reason:
            message = completed_message(got)
            break
        sleep(10)
    if reason == "Succeeded" and copied_nothing(message):
        out(
            f"error: the copy before the upgrade copied nothing: K8up ended the Backup {name} '{NOTHING}' (no pod or "
            f"volume to back up when it started) and wrote no snapshot. The upgrade is not applied, {data_version} "
            f"keeps running; sync {service} again."
        )
        return 1
    if reason != "Succeeded":
        what = "failed" if reason == "Failed" else f"did not end within {timeout}s"
        out(
            f"error: the copy before the upgrade {what}: the upgrade is not applied, {data_version} keeps running. "
            f"Its Jobs: kubectl -n {ns} get jobs -l k8up.io/owned-by=backup_{name}; once fixed, sync {service} again."
        )
        return 1
    # Its snapshot: the one K8up lists now and did not before (K8up lists them at the end of a
    # backup, sometimes after the Backup ends).
    new = {}
    # A Snapshot K8up lists late, of a backup that started before this one, is not the copy.
    since = iso(started - datetime.timedelta(minutes=1))
    for _ in range(60):
        new = {i: s for i, s in snapshots(api, ns).items() if i not in before and (s.get("date") or "9") >= since}
        if new:
            break
        sleep(5)
    if len(new) != 1 or not next(iter(new.values())).get("paths"):
        out(
            f"error: K8up lists {len(new)} new snapshot(s) after the Backup {name} ({', '.join(new) or 'none'}), "
            f"expected its own, with a path: the upgrade is not applied; sync again to take a new copy "
            f"(restic snapshots --tag {name} tells them apart)."
        )
        return 1
    snapshot_id, snapshot = next(iter(new.items()))
    data = {
        "service": service,
        "from": data_version,
        "to": version,
        "snapshot": snapshot_id,
        "snapshotDate": snapshot.get("date") or "",
        "paths": ",".join(snapshot.get("paths") or []),
        "backup": name,
        "takenAt": iso(started),
    }
    cm = {
        "apiVersion": "v1",
        "kind": "ConfigMap",
        "metadata": {
            "name": f"{service}-pre-upgrade",
            "namespace": ns,
            "labels": {"app.kubernetes.io/part-of": service, "app.kubernetes.io/component": "pre-upgrade-copy"},
        },
        "data": data,
    }
    path = f"/api/v1/namespaces/{ns}/configmaps"
    if api.request("GET", f"{path}/{service}-pre-upgrade") is None:
        api.request("POST", path, cm)
    else:
        api.request("PUT", f"{path}/{service}-pre-upgrade", cm)
    if rollback:
        # A new version: the mark of an older rollback has done its job.
        api.request("DELETE", f"{path}/{service}-rollback")
    out(f"Copy taken: snapshot {snapshot_id} ({data['snapshotDate']}), recorded in {ns}/{service}-pre-upgrade. Upgrading to {version}.")
    return 0


def main():
    try:
        return run(Api(), os.environ)
    except (ApiError, OSError, ValueError) as e:
        print(f"error: {e}: the upgrade is not applied.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
