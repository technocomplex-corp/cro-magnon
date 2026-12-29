#!/usr/bin/env python3
"""A fake kubectl for test/backup/rollback.sh: the cluster is one JSON file ($FAKE_STATE), objects
keyed `<kind>/<namespace>/<name>`; every call is logged to $FAKE_LOG. It plays K8up's part (a Backup
succeeds, or fails with $FAKE_STATE's `backupFails`, and adds a snapshot) and Argo CD's (an
`operation` patched on an Application ends Succeeded, and is recorded in `synced`). The namespace
holds the service's pod, Running with its backup command, unless $FAKE_STATE's `noPod`; label
selectors are not evaluated."""

import json
import os
import subprocess
import sys
import time

KINDS = {
    "applications.argoproj.io": "application",
    "configmap": "configmap",
    "configmaps": "configmap",
    "snapshots.k8up.io": "snapshot",
    "schedules.k8up.io": "schedule",
    "backups.k8up.io": "backup",
    "jobs": "job",
    "pods": "pod",
    "persistentvolumeclaims": "persistentvolumeclaim",
}


def merge(target, patch):
    """JSON merge patch (RFC 7386)."""
    if not isinstance(patch, dict):
        return patch
    target = dict(target) if isinstance(target, dict) else {}
    for k, v in patch.items():
        if v is None:
            target.pop(k, None)
        else:
            target[k] = merge(target.get(k), v)
    return target


def main(argv):
    state_file = os.environ["FAKE_STATE"]
    with open(state_file, encoding="utf-8") as f:
        state = json.load(f)
    objects = state.setdefault("objects", {})
    ns, args, i = "default", [], 0
    while i < len(argv):
        a = argv[i]
        if a in ("--namespace", "-n"):
            ns = argv[i + 1]
            i += 2
        elif a == "--context":
            i += 2
        else:
            args.append(a)
            i += 1
    with open(os.environ["FAKE_LOG"], "a", encoding="utf-8") as log:
        log.write(f"-n {ns} {' '.join(args)}\n")

    def save():
        with open(state_file, "w", encoding="utf-8") as f:
            json.dump(state, f, indent=1)

    def opt(name):
        return args[args.index(name) + 1] if name in args else None

    verb = args[0]
    if verb == "get":
        kind = KINDS[args[1]]
        name = args[2] if len(args) > 2 and not args[2].startswith("-") else None
        output = opt("-o") or ""
        if name is None:
            items = [o for k, o in objects.items() if k.startswith(f"{kind}/{ns}/")]
            if kind == "pod" and not items and not state.get("noPod"):
                items = [{"metadata": {"name": "service-1", "annotations": {"k8up.io/backupcommand": "dump"}},
                          "status": {"phase": "Running"}}]
            if output == "name":
                print("\n".join(f"{kind}/{(o.get('metadata') or {}).get('name')}" for o in items))
            else:
                print(json.dumps({"items": items}))
            return 0
        obj = objects.get(f"{kind}/{ns}/{name}")
        if obj is None:
            print(f'Error from server (NotFound): {args[1]} "{name}" not found', file=sys.stderr)
            return 1
        if output.startswith("jsonpath="):
            path = output[len("jsonpath="):]
            if path == "{.spec.syncPolicy.automated}":
                auto = (obj.get("spec") or {}).get("syncPolicy", {}).get("automated")
                print(json.dumps(auto, separators=(",", ":")) if auto else "", end="")
            elif "Completed" in path and path.endswith(".message}"):
                print(state.get("backupMessage", ""), end="")
            elif "Completed" in path:
                print("Failed" if state.get("backupFails") else "Succeeded", end="")
            return 0
        print(json.dumps(obj))
        return 0
    if verb in ("create", "apply"):
        obj = json.loads(subprocess.run(["yq", "-o", "json", "."], input=sys.stdin.read(), capture_output=True,
                                        text=True, check=True).stdout)
        kind = KINDS.get(obj["kind"].lower() + "s.k8up.io") or obj["kind"].lower()
        rns = obj["metadata"].get("namespace") or ns
        objects[f"{kind}/{rns}/{obj['metadata']['name']}"] = obj
        if obj["kind"] == "Backup" and not state.get("backupFails"):
            n = len([k for k in objects if k.startswith("snapshot/")])
            sid = f"{n + 1:x}" * 64
            objects[f"snapshot/{rns}/{sid[:12]}"] = {"spec": {"id": sid[:64], "date": "2099-01-01T00:00:00Z", "paths": ["/x.tar"]}}
        save()
        return 0
    if verb == "patch":
        kind = KINDS[args[1]]
        key = f"{kind}/{ns}/{args[2]}"
        if key not in objects:
            print("not found", file=sys.stderr)
            return 1
        patch = json.loads(opt("--patch"))
        obj = merge(objects[key], patch)
        if kind == "application" and "operation" in patch:
            op = obj.pop("operation")
            state.setdefault("synced", []).append({"app": args[2], "sync": op["sync"], "held": held(objects)})
            obj.setdefault("status", {})["operationState"] = {
                "operation": op,
                "phase": state.get("syncPhase", "Succeeded"),
                "startedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            }
        objects[key] = obj
        save()
        return 0
    print(f"fake kubectl: unexpected {' '.join(args)}", file=sys.stderr)
    return 2


def held(objects):
    """The Applications whose automatic sync is off."""
    return sorted(k.split("/")[2] for k, o in objects.items()
                  if k.startswith("application/") and not (o.get("spec") or {}).get("syncPolicy", {}).get("automated"))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
