#!/usr/bin/env python3
"""Checks the RBAC that charts/agent-reader renders (docs/agent-reader.md#tests).

An offline `kubectl auth can-i`: it resolves, as Kubernetes' RBAC authorizer does, the rules that
the rendered ClusterRoleBindings and RoleBindings give each ServiceAccount, then checks that:
  - every one can get, list and watch what the agents read (workloads, pods and their logs,
    events, nodes, namespaces, configmaps, the factory's custom resources...);
  - none can do anything on Secrets, nor exec, attach, port-forward, proxy, ask a token, nor use any
    verb but get, list and watch, on any resource, including resources the role does not name;
  - the role is written so that this holds for resources added later: no wildcard, no
    nonResourceURLs, no aggregation.

Usage: agent_reader_rbac.py MANIFEST.json NAMESPACE/NAME...  (one JSON document per line, as from
`yq -o=json -I=0`; the ServiceAccounts to check). With --self-test, checks that broken roles are
refused.
"""

import copy
import json
import sys

READ = ("get", "list", "watch")
WRITE = ("create", "update", "patch", "delete", "deletecollection")
# Verbs that act without being writes: impersonation, RBAC's escalation guards, CSR approval.
SPECIAL = ("impersonate", "bind", "escalate", "approve", "sign", "use", "*")

# (group, resource) the agents must read, from the issue's acceptance criteria.
MUST_READ = [
    ("", "pods"), ("", "pods/log"), ("", "events"), ("events.k8s.io", "events"),
    ("apps", "deployments"), ("apps", "statefulsets"), ("apps", "daemonsets"), ("apps", "replicasets"),
    ("batch", "jobs"), ("batch", "cronjobs"), ("", "persistentvolumeclaims"), ("", "services"),
    ("networking.k8s.io", "ingresses"), ("", "nodes"), ("", "namespaces"), ("", "configmaps"),
    ("argoproj.io", "applications"), ("argoproj.io", "appprojects"),
    ("k8up.io", "schedules"), ("k8up.io", "backups"), ("k8up.io", "restores"), ("k8up.io", "snapshots"),
    ("external-secrets.io", "externalsecrets"), ("external-secrets.io", "clustersecretstores"),
    ("keda.sh", "scaledjobs"), ("keda.sh", "scaledobjects"),
]
# (group, resource, verbs) no subject may have, whatever else the role holds.
MUST_NOT = [
    ("", "secrets", READ + WRITE + SPECIAL),
    ("", "pods/exec", ("get", "create")),
    ("", "pods/attach", ("get", "create")),
    ("", "pods/portforward", ("get", "create")),
    ("", "pods/proxy", READ + WRITE),
    ("", "nodes/proxy", READ + WRITE),
    ("", "services/proxy", READ + WRITE),
    ("", "serviceaccounts/token", ("create",) + READ),
    ("", "pods/ephemeralcontainers", ("get", "update", "patch")),
    ("", "pods/eviction", ("create",)),
    ("", "users", ("impersonate",)),
    ("", "groups", ("impersonate",)),
    ("", "serviceaccounts", ("impersonate",)),
    ("authentication.k8s.io", "userextras/scopes", ("impersonate",)),
    ("rbac.authorization.k8s.io", "clusterroles", ("bind", "escalate")),
    ("rbac.authorization.k8s.io", "roles", ("bind", "escalate")),
    ("certificates.k8s.io", "certificatesigningrequests", ("create",) + READ),
    ("certificates.k8s.io", "signers", ("approve", "sign")),
    ("external-secrets.io", "pushsecrets", WRITE),
    ("generators.external-secrets.io", "passwords", READ + ("create",)),
    ("keda.sh", "triggerauthentications", READ),
    ("keda.sh", "clustertriggerauthentications", READ),
    ("operator.victoriametrics.com", "vmusers", READ),
    ("operator.victoriametrics.com", "vmauths", READ),
    ("operator.victoriametrics.com", "vmalertmanagerconfigs", READ),
    ("operator.victoriametrics.com", "vmalertmanagers", READ),
    ("example.com", "anything", READ + WRITE),
]


def resource_matches(rule_resource, resource):
    """RBAC's ResourceMatches: '*', the exact resource[/subresource], or '*/subresource'."""
    if rule_resource == "*" or rule_resource == resource:
        return True
    return "/" in resource and rule_resource == "*/" + resource.split("/", 1)[1]


def allows(rule, verb, group, resource):
    return (
        any(v in ("*", verb) for v in rule.get("verbs") or [])
        and any(g in ("*", group) for g in rule.get("apiGroups") or [])
        and any(resource_matches(r, resource) for r in rule.get("resources") or [])
        # A rule with resourceNames allows only those objects, never a list: count it as allowing,
        # the stricter reading for a check of what is refused.
    )


def rules_of(docs, namespace, name):
    """The rules that the bindings of the manifests give the ServiceAccount NAMESPACE/NAME, and
    the roles they come from. A binding to a role the manifests do not hold is an error: it could
    hold anything."""
    roles = {(d["kind"], (d.get("metadata") or {}).get("namespace"), d["metadata"]["name"]): d
             for d in docs if d.get("kind") in ("ClusterRole", "Role")}
    found, errors = [], []
    for d in docs:
        if d.get("kind") not in ("ClusterRoleBinding", "RoleBinding"):
            continue
        meta = d.get("metadata") or {}
        for s in d.get("subjects") or []:
            if s.get("kind") == "ServiceAccount" and s.get("name") == name and s.get("namespace") == namespace:
                break
            # The same identity, named as a user.
            if s.get("kind") == "User" and s.get("name") == f"system:serviceaccount:{namespace}:{name}":
                break
            if s.get("kind") == "Group" and s.get("name") in (
                    "system:serviceaccounts", "system:serviceaccounts:" + namespace, "system:authenticated"):
                break
        else:
            continue
        ref = d.get("roleRef") or {}
        key = (ref.get("kind"), meta.get("namespace") if ref.get("kind") == "Role" else None, ref.get("name"))
        role = roles.get(key)
        if role is None:
            errors.append(f"{d['kind']}/{meta.get('name')} binds {ref.get('kind')}/{ref.get('name')}, which is not rendered")
            continue
        found.append(role)
    return found, errors


def check(docs, subjects):
    """The list of failures; empty when the RBAC is as it must be."""
    failures = []
    for d in docs:
        kind = d.get("kind")
        if kind not in ("ClusterRole", "Role"):
            continue
        name = f"{kind}/{d['metadata']['name']}"
        if d.get("aggregationRule"):
            failures.append(f"{name} aggregates other roles: what it grants cannot be checked")
        for i, rule in enumerate(d.get("rules") or []):
            where = f"{name} rules[{i}]"
            if rule.get("nonResourceURLs"):
                failures.append(f"{where} grants nonResourceURLs")
            bad_verbs = [v for v in rule.get("verbs") or [] if v not in READ]
            if bad_verbs:
                failures.append(f"{where} grants verbs other than get, list and watch: {bad_verbs}")
            for field in ("apiGroups", "resources", "verbs"):
                if any("*" in str(x) for x in rule.get(field) or []):
                    failures.append(f"{where} has a wildcard in {field}: name every resource")
            if any(str(r).split("/")[0] == "secrets" for r in rule.get("resources") or []):
                failures.append(f"{where} names secrets")
    for subject in subjects:
        namespace, name = subject.split("/", 1)
        roles, errors = rules_of(docs, namespace, name)
        failures += errors
        if not roles:
            failures.append(f"{subject}: no binding gives it a role")
            continue
        rules = [r for role in roles for r in role.get("rules") or []]
        can = lambda verb, group, resource: any(allows(r, verb, group, resource) for r in rules)  # noqa: E731
        for group, resource in MUST_READ:
            for verb in READ:
                if not can(verb, group, resource):
                    failures.append(f"{subject} cannot {verb} {resource}{'.' + group if group else ''}")
        for group, resource, verbs in MUST_NOT:
            for verb in verbs:
                if can(verb, group, resource):
                    failures.append(f"{subject} can {verb} {resource}{'.' + group if group else ''}")
        # No write nor special verb on anything the role names.
        for rule in rules:
            for group in rule.get("apiGroups") or []:
                for resource in rule.get("resources") or []:
                    for verb in WRITE + SPECIAL:
                        if verb != "*" and can(verb, group, resource):
                            failures.append(f"{subject} can {verb} {resource}{'.' + group if group else ''}")
    return failures


def load(paths):
    docs = []
    for path in paths:
        with open(path, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line and line != "null":
                    doc = json.loads(line)
                    if isinstance(doc, dict) and doc.get("kind"):
                        docs.append(doc)
    return docs


def self_test():
    """Broken roles must be refused."""
    role = {"kind": "ClusterRole", "metadata": {"name": "r"}, "rules": [
        {"apiGroups": [g], "resources": [r], "verbs": list(READ)} for g, r in MUST_READ]}
    binding = {"kind": "ClusterRoleBinding", "metadata": {"name": "b"},
               "roleRef": {"kind": "ClusterRole", "name": "r"},
               "subjects": [{"kind": "ServiceAccount", "name": "sa", "namespace": "ns"}]}
    assert check([role, binding], ["ns/sa"]) == [], check([role, binding], ["ns/sa"])
    broken = {
        "secrets": {"apiGroups": [""], "resources": ["secrets"], "verbs": ["get"]},
        "exec": {"apiGroups": [""], "resources": ["pods/exec"], "verbs": ["get"]},
        "write": {"apiGroups": ["apps"], "resources": ["deployments"], "verbs": ["patch"]},
        "wildcard resource": {"apiGroups": [""], "resources": ["*"], "verbs": ["get"]},
        "wildcard group": {"apiGroups": ["*"], "resources": ["pods"], "verbs": ["get"]},
        "wildcard verb": {"apiGroups": [""], "resources": ["pods"], "verbs": ["*"]},
        "subresource wildcard": {"apiGroups": [""], "resources": ["*/exec"], "verbs": ["get"]},
        "token": {"apiGroups": [""], "resources": ["serviceaccounts/token"], "verbs": ["create"]},
        "impersonate": {"apiGroups": [""], "resources": ["users"], "verbs": ["impersonate"]},
        "nonResourceURLs": {"nonResourceURLs": ["/metrics"], "verbs": ["get"]},
    }
    for what, rule in broken.items():
        bad = copy.deepcopy(role)
        bad["rules"].append(rule)
        assert check([bad, binding], ["ns/sa"]), f"a role with {what} passes"
    missing = copy.deepcopy(role)
    missing["rules"] = [r for r in missing["rules"] if r["resources"] != ["pods/log"]]
    assert check([missing, binding], ["ns/sa"]), "a role without pods/log passes"
    aggregated = copy.deepcopy(role)
    aggregated["aggregationRule"] = {"clusterRoleSelectors": [{"matchLabels": {"x": "y"}}]}
    assert check([aggregated, binding], ["ns/sa"]), "an aggregated role passes"
    other = {"kind": "ClusterRole", "metadata": {"name": "admin"},
             "rules": [{"apiGroups": ["*"], "resources": ["*"], "verbs": ["*"]}]}
    extra = {"kind": "ClusterRoleBinding", "metadata": {"name": "b2"},
             "roleRef": {"kind": "ClusterRole", "name": "admin"},
             "subjects": [{"kind": "ServiceAccount", "name": "sa", "namespace": "ns"}]}
    assert check([role, binding, other, extra], ["ns/sa"]), "a second binding to a broad role passes"
    as_user = copy.deepcopy(extra)
    as_user["subjects"] = [{"kind": "User", "name": "system:serviceaccount:ns:sa"}]
    assert check([role, binding, other, as_user], ["ns/sa"]), "a broad role bound to the account as a user passes"
    unknown = copy.deepcopy(extra)
    unknown["roleRef"]["name"] = "cluster-admin"
    assert check([role, binding, unknown], ["ns/sa"]), "a binding to a role that is not rendered passes"
    assert check([role, binding], ["ns/other"]), "a subject without a binding passes"
    print("OK: agent_reader_rbac.py self-test")


def main(argv):
    if argv == ["--self-test"]:
        self_test()
        return 0
    paths = [a for a in argv if a.endswith(".json")]
    subjects = [a for a in argv if not a.endswith(".json")]
    if not paths or not subjects or any("/" not in s for s in subjects):
        print(__doc__, file=sys.stderr)
        return 2
    failures = check(load(paths), subjects)
    for failure in failures:
        print(f"FAIL: {failure}", file=sys.stderr)
    if failures:
        return 1
    print(f"OK: read-only RBAC for {', '.join(subjects)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
