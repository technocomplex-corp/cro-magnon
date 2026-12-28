#!/usr/bin/env python3
"""Checks the pod templates of rendered manifests for names the Kubernetes API refuses.

kubeconform validates against the OpenAPI schemas, which do not carry the API server's own
rules: a container name used twice in one pod (initContainers and containers included) passes
kubeconform and is refused by the API server ("Duplicate value"), as are a volume name used
twice, a volume mount of an unknown volume and a mount path used twice in one container. The check
assumes that no mutating admission webhook adds volumes to the forge's pods.

Usage: pod_rules.py MANIFEST.json...  (one JSON document per line, as from
`yq -o=json -I=0`). With --self-test, checks that a broken pod is refused.
"""

import json
import sys

CONTAINER_LISTS = ("initContainers", "containers", "ephemeralContainers")
# Workloads whose spec.template is a pod template (custom resources such as an ApplicationSet
# also have a spec.template.spec, which is not a pod).
WORKLOADS = {
    ("apps/v1", "Deployment"),
    ("apps/v1", "StatefulSet"),
    ("apps/v1", "DaemonSet"),
    ("apps/v1", "ReplicaSet"),
    ("batch/v1", "Job"),
    ("v1", "ReplicationController"),
}


def dig(obj, *keys):
    """obj[k1][k2]..., or {} when a level is missing or null."""
    for key in keys:
        obj = obj.get(key) if isinstance(obj, dict) else None
    return obj if isinstance(obj, dict) else {}


def pod_specs(obj):
    """Yields (path, pod spec, extra volume names) for every pod template of a resource, CronJobs
    and KEDA's ScaledJobs included. A StatefulSet's volumeClaimTemplates are volumes of its pods too."""
    kind, api = obj.get("kind"), obj.get("apiVersion")
    if (api, kind) == ("v1", "Pod"):
        yield "spec", dig(obj, "spec"), []
    elif (api, kind) == ("batch/v1", "CronJob"):
        yield "spec.jobTemplate.spec.template.spec", dig(obj, "spec", "jobTemplate", "spec", "template", "spec"), []
    elif (api, kind) == ("keda.sh/v1alpha1", "ScaledJob"):
        yield "spec.jobTargetRef.template.spec", dig(obj, "spec", "jobTargetRef", "template", "spec"), []
    elif (api, kind) in WORKLOADS:
        claims = [dig(c, "metadata").get("name") for c in dig(obj, "spec").get("volumeClaimTemplates") or []]
        yield "spec.template.spec", dig(obj, "spec", "template", "spec"), claims


def duplicates(names):
    seen, dups = set(), []
    for name in names:
        if name in seen and name not in dups:
            dups.append(name)
        seen.add(name)
    return dups


def check_pod(spec, claims=()):
    errors = []
    containers = [(lst, c) for lst in CONTAINER_LISTS for c in spec.get(lst) or []]
    for name in duplicates(c.get("name") for _, c in containers):
        lists = sorted({lst for lst, c in containers if c.get("name") == name})
        errors.append(f"container name {name!r} used more than once ({', '.join(lists)})")
    volumes = [v.get("name") for v in spec.get("volumes") or []]
    for name in duplicates(volumes):
        errors.append(f"volume name {name!r} used more than once")
    known = set(volumes) | set(claims)
    for lst, c in containers:
        mounts = c.get("volumeMounts") or []
        for mount in mounts:
            if mount.get("name") not in known:
                errors.append(f"{lst} {c.get('name')!r} mounts unknown volume {mount.get('name')!r}")
        for path in duplicates(m.get("mountPath") for m in mounts):
            errors.append(f"{lst} {c.get('name')!r} mounts {path!r} more than once")
        for port in duplicates(p["name"] for p in c.get("ports") or [] if p.get("name")):
            errors.append(f"{lst} {c.get('name')!r} names port {port!r} more than once")
    return errors


def check_file(path):
    errors, pods = [], 0
    with open(path, encoding="utf-8") as f:
        for line in f:
            obj = json.loads(line) if line.strip() else None
            if not isinstance(obj, dict):
                continue
            meta = obj.get("metadata") or {}
            for where, spec, claims in pod_specs(obj):
                pods += 1
                for error in check_pod(spec, claims):
                    errors.append(f"{path}: {obj.get('kind')} {meta.get('namespace', '')}/{meta.get('name')} {where}: {error}")
    return errors, pods


def self_test():
    bad = {
        "initContainers": [{"name": "runner", "volumeMounts": [{"name": "missing", "mountPath": "/a"}]}],
        "containers": [{"name": "runner", "volumeMounts": [{"name": "v", "mountPath": "/b"}, {"name": "v", "mountPath": "/b"}]}],
        "volumes": [{"name": "v"}, {"name": "v"}],
    }
    errors = check_pod(bad)
    expected = ("container name 'runner'", "volume name 'v'", "unknown volume 'missing'", "mounts '/b' more than once")
    missing = [e for e in expected if not any(e in error for error in errors)]
    good = {"initContainers": [{"name": "init"}], "containers": [{"name": "main"}]}
    if missing or check_pod(good):
        print(f"FAIL: self-test (missing {missing}, errors on a valid pod: {check_pod(good)})", file=sys.stderr)
        return 1
    cronjob = {"apiVersion": "batch/v1", "kind": "CronJob", "spec": {"jobTemplate": {"spec": {"template": {"spec": bad}}}}}
    if not any(check_pod(spec, claims) for _, spec, claims in pod_specs(cronjob)):
        print("FAIL: self-test (the pod template of a CronJob is not checked)", file=sys.stderr)
        return 1
    scaledjob = {"apiVersion": "keda.sh/v1alpha1", "kind": "ScaledJob", "spec": {"jobTargetRef": {"template": {"spec": bad}}}}
    if not any(check_pod(spec, claims) for _, spec, claims in pod_specs(scaledjob)):
        print("FAIL: self-test (the pod template of a ScaledJob is not checked)", file=sys.stderr)
        return 1
    statefulset = {
        "apiVersion": "apps/v1",
        "kind": "StatefulSet",
        "spec": {
            "template": {"spec": {"containers": [{"name": "c", "volumeMounts": [{"name": "data", "mountPath": "/d"}]}]}},
            "volumeClaimTemplates": [{"metadata": {"name": "data"}}],
        },
    }
    if any(check_pod(spec, claims) for _, spec, claims in pod_specs(statefulset)):
        print("FAIL: self-test (a StatefulSet's volumeClaimTemplates are not volumes)", file=sys.stderr)
        return 1
    odd = {"apiVersion": "batch/v1", "kind": "CronJob", "spec": {"jobTemplate": {"spec": {"template": None}}}}
    appset = {"apiVersion": "argoproj.io/v1alpha1", "kind": "ApplicationSet", "spec": {"template": {"spec": bad}}}
    if [p for o in (odd, appset) for _, spec, claims in pod_specs(o) if check_pod(spec, claims)]:
        print("FAIL: self-test (a null template or a custom resource is checked as a pod)", file=sys.stderr)
        return 1
    return 0


def main(argv):
    if argv == ["--self-test"]:
        return self_test()
    errors, pods = [], 0
    for path in argv:
        file_errors, file_pods = check_file(path)
        errors += file_errors
        pods += file_pods
    for error in errors:
        print(f"FAIL: {error}", file=sys.stderr)
    if errors:
        return 1
    print(f"    {pods} pod templates: names unique, mounts resolved")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
