#!/usr/bin/env python3
"""The checks of the agent gateway's test against a running agentgateway (docs/agent-gateway.md#tests),
called by gateway.sh for each scenario:

  rules     the rule allows ServiceAccount agents/ops the tools echo and add of backend `fake`:
            ops sees and calls only those; agents/dev, with no rule, sees and calls nothing;
            a missing, wrong-audience, wrong-issuer, expired or unknown-key token is refused
  rotated   the cluster's keys changed (the JWKS fetcher wrote the new ones): a token of the new
            key (--new) is accepted, one of the old key (--old) refused
  no-rules  no access rule at all: a valid token sees no tool and calls none (deny by default)
  audit     the gateway's request log names the agent, the tool and the decision of each call

Usage: gateway_test.py SCENARIO [--new KEY --old KEY] --url URL --issuer ISSUER --keys DIR --calls FILE --log FILE
"""

import argparse
import json
import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mcp_client import HTTPStatusError, Session  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
AUDIENCE = "agent-gateway"


class Check:
    def __init__(self):
        self.failures = 0

    def __call__(self, ok, message):
        print(f"{'ok  ' if ok else 'FAIL'} {message}", flush=True)
        if not ok:
            self.failures += 1


def token(args, key, name="ops", namespace="agents", audience=AUDIENCE, issuer=None, expires_in=600):
    return subprocess.run(
        [sys.executable, os.path.join(HERE, "tokens.py"), "token", os.path.join(args.keys, key),
         issuer or args.issuer, audience, namespace, name, str(expires_in)],
        check=True, capture_output=True, text=True,
    ).stdout.strip()


def calls(args):
    with open(args.calls, encoding="utf-8") as f:
        return f.read().split()


def refused(response):
    return "error" in response or (response.get("result") or {}).get("isError") is True


def session(args, tok):
    s = Session(args.url, tok)
    s.initialize()
    return s


def call(s, name, arguments=None):
    """tools/call; a refusal may come as an HTTP error, a JSON-RPC error or an error result."""
    try:
        return s.call(name, arguments)
    except HTTPStatusError as error:
        return {"error": {"http": error.status, "body": error.body}}


def rejected_at_login(args, tok):
    try:
        Session(args.url, tok).initialize()
    except HTTPStatusError as error:
        return error.status == 401
    return False


def scenario_rules(args, check):
    before = len(calls(args))
    ops = session(args, token(args, "key1.pem"))
    check(ops.tool_names() == ["fake_add", "fake_echo"], f"ops sees exactly the allowed tools: {ops.tool_names()}")
    echo = call(ops, "fake_echo", {"text": "hello"})
    check(not refused(echo) and echo["result"]["content"][0]["text"] == "hello", "ops calls an allowed tool")
    add = call(ops, "fake_add", {"a": 2, "b": 3})
    check(not refused(add) and add["result"]["content"][0]["text"] == "5", "ops calls the other allowed tool")
    check(refused(call(ops, "fake_secret")), "ops cannot call a tool its rule does not list")

    dev = session(args, token(args, "key1.pem", name="dev"))
    check(dev.tool_names() == [], f"dev, with no rule, sees no tool: {dev.tool_names()}")
    check(refused(call(dev, "fake_echo", {"text": "x"})), "dev cannot call a tool")
    # Same name, other namespace: the rule names one ServiceAccount, not a name.
    other = session(args, token(args, "key1.pem", namespace="elsewhere"))
    check(other.tool_names() == [], "ops of another namespace sees no tool")

    check(rejected_at_login(args, None), "no token: refused (401)")
    check(rejected_at_login(args, token(args, "key1.pem", audience="https://kubernetes.default.svc")),
          "a token of another audience (a pod's default token): refused")
    check(rejected_at_login(args, token(args, "key1.pem", issuer="https://issuer.example.com")),
          "a token of another issuer: refused")
    check(rejected_at_login(args, token(args, "key1.pem", expires_in=-120)), "an expired token: refused")
    check(rejected_at_login(args, token(args, "other.pem")), "a token of a key id the cluster does not have: refused")
    check(rejected_at_login(args, token(args, "forged/key1.pem")),
          "a token signed by another key under the key id of the cluster's: refused")
    check(rejected_at_login(args, token(args, "key1.pem")[:-4] + "AAAA"), "a token with a broken signature: refused")

    made = calls(args)[before:]
    check(made == ["echo", "add"], f"only the allowed calls reached the MCP server: {made}")


def scenario_rotated(args, check):
    deadline = time.time() + 20
    while True:
        try:
            ops = session(args, token(args, args.new))
            break
        except HTTPStatusError:
            if time.time() > deadline:
                check(False, "a token of the cluster's new key is accepted after the fetcher's refresh")
                return
            time.sleep(0.5)
    check(ops.tool_names() == ["fake_add", "fake_echo"], "a token of the cluster's new key is accepted after the fetcher's refresh")
    check(rejected_at_login(args, token(args, args.old)), "a token of the removed key is refused")


def scenario_no_rules(args, check):
    before = len(calls(args))
    ops = session(args, token(args, "key3.pem"))
    check(ops.tool_names() == [], f"no rule: a valid token sees no tool: {ops.tool_names()}")
    check(refused(call(ops, "fake_echo", {"text": "x"})), "no rule: a valid token calls no tool")
    check(calls(args)[before:] == [], "no rule: no call reached the MCP server")


def scenario_audit(args, check):
    entries = []
    with open(args.log, encoding="utf-8") as f:
        for line in f:
            try:
                entry = json.loads(line)
            except ValueError:
                continue
            if entry.get("scope") == "request":
                entries.append(entry)
    ops = "system:serviceaccount:agents:ops"

    def found(**fields):
        return any(all(entry.get(k) == v for k, v in fields.items()) for entry in entries)

    check(found(**{"jwt.sub": ops, "mcp.method.name": "tools/call", "mcp.target": "fake", "gen_ai.tool.name": "echo", "http.status": 200}),
          "an allowed call is logged with its agent, backend, tool and status")
    check(found(**{"jwt.sub": ops, "mcp.method.name": "tools/call", "gen_ai.tool.name": "secret", "reason": "Authorization"}),
          "a refused call is logged with its agent, tool and the reason of the refusal")
    check(found(**{"http.status": 401, "reason": "JwtAuth"}), "a refused token is logged")
    check(not any("mcp.session.id" in entry for entry in entries), "no MCP session id in the log")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("scenario", choices=["rules", "rotated", "no-rules", "audit"])
    for name in ("url", "issuer", "keys", "calls", "log"):
        parser.add_argument(f"--{name}", required=True)
    parser.add_argument("--new", help="rotated: the cluster's new key")
    parser.add_argument("--old", help="rotated: the key it removed")
    args = parser.parse_args()
    check = Check()
    {"rules": scenario_rules, "rotated": scenario_rotated, "no-rules": scenario_no_rules, "audit": scenario_audit}[args.scenario](args, check)
    if check.failures:
        sys.exit(f"{check.failures} check(s) failed in scenario {args.scenario}")


if __name__ == "__main__":
    main()
