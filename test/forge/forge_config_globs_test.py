#!/usr/bin/env python3
"""Tests of complement_globs (charts/forge-config/scripts/forge_config.py) and of the agreement
between Dev's branch prefixes and the commitlint preset's types (docs/forge.md#how-the-protections-work).

The globs are matched as Forgejo does (gobwas/glob with `/` as separator, for the parts used here:
`{a,b}`, `[!abc]`, `**`), translated to regular expressions.
"""

import importlib.util
import itertools
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCRIPT = os.path.join(ROOT, "charts", "forge-config", "scripts", "forge_config.py")
VALUES = os.path.join(ROOT, "charts", "forge-config", "values.yaml")
PRESET = os.path.join(ROOT, "presets", "commitlint", "index.js")

spec = importlib.util.spec_from_file_location("forge_config", SCRIPT)
forge_config = importlib.util.module_from_spec(spec)
spec.loader.exec_module(forge_config)

failures = []


def check(name, ok, detail=""):
    print(("ok  " if ok else "FAIL") + f" {name}" + (f": {detail}" if detail and not ok else ""))
    if not ok:
        failures.append(name)


def to_regex(glob):
    out, i = [], 0
    while i < len(glob):
        c = glob[i]
        if glob.startswith("**", i):
            out.append(".*")
            i += 2
        elif c == "*":
            out.append("[^/]*")
            i += 1
        elif c == "[":
            end = glob.index("]", i)
            body = glob[i + 1:end]
            negate = body.startswith("!")
            chars = re.escape(body[1:] if negate else body)
            out.append(f"[{'^' if negate else ''}{chars}]")
            i = end + 1
        elif c == "{":
            out.append("(?:")
            i += 1
        elif c == "}":
            out.append(")")
            i += 1
        elif c == ",":
            out.append("|")
            i += 1
        else:
            out.append(re.escape(c))
            i += 1
    return re.compile("".join(out) + r"\Z")


def samples(prefixes):
    names = {"main", "x", "release/1.0", "feature", "a/b/c"}
    for prefix in prefixes:
        stem = prefix[:-1]
        for n in range(1, len(prefix) + 1):
            names.add(prefix[:n])
            names.add(prefix[:n] + "x")
            names.add(prefix[:n] + "-1")
        names.update({prefix + "1-a", prefix + "a/b", stem + "x/1", stem + "/", stem + "s/1"})
    for a, b in itertools.product("abcdefghijklmnopqrstuvwxyz/-", repeat=2):
        names.add(a + b)
    return sorted(names)


def check_globs(label, prefixes, max_length=forge_config.MAX_RULE_NAME):
    globs = forge_config.complement_globs(prefixes, max_length)
    regexes = [to_regex(g) for g in globs]
    wrong = []
    for name in samples(prefixes):
        allowed = any(name.startswith(p) for p in prefixes)
        matched = [g for g, r in zip(globs, regexes) if r.match(name)]
        if allowed == bool(matched):
            wrong.append(f"{name!r} matched by {matched}" if matched else f"{name!r} unprotected")
    check(f"{label}: globs protect exactly the names outside the prefixes", not wrong, "; ".join(wrong[:5]))
    long = [g for g in globs if len(g) > max_length]
    check(f"{label}: every glob fits in {max_length} characters", not long, ", ".join(long))
    return globs


def dev_prefixes():
    out = subprocess.run(["yq", "-o=json", ".accounts.dev.branchPrefixes", VALUES],
                         check=True, capture_output=True, text=True).stdout
    return json.loads(out)


def all_prefixes():
    out = subprocess.run(["yq", "-o=json", "[.accounts[].branchPrefixes // [] | .[]]", VALUES],
                         check=True, capture_output=True, text=True).stdout
    return sorted(json.loads(out))


def preset_types():
    text = open(PRESET, encoding="utf-8").read()
    match = re.search(r"['\"]type-enum['\"]\s*:\s*\[\s*2\s*,\s*['\"]always['\"]\s*,\s*\[([^\]]*)\]", text)
    if not match:
        return None
    return re.findall(r"['\"]([a-z]+)['\"]", match.group(1))


check_globs("before issue #152", ["feat/", "fix/", "renovate/", "tune/"])
check_globs("the chart's prefixes", all_prefixes())
small = check_globs("a glob split at 40 characters", ["refactor/", "renovate/", "revert/"], 40)
check("a split glob gives several rules", len(small) > 2, str(small))
check("no prefix: everything protected", forge_config.complement_globs([]) == ["**"])

types = preset_types()
check("the preset lists its types (type-enum)", types is not None)
if types is not None:
    wanted = sorted([f"{t}/" for t in types] + ["tune/"])
    have = sorted(dev_prefixes())
    check("Dev's branch prefixes are the preset's types and tune/", have == wanted,
          f"branchPrefixes {have}, expected {wanted}")

if failures:
    sys.exit(f"{len(failures)} check(s) failed")
