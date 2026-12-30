#!/usr/bin/env python3
"""A small MCP server for the agent gateway's test (docs/agent-gateway.md#tests).

Streamable HTTP on /mcp, stateless, JSON responses only, Python's standard library only. Its
tools are `echo`, `add` and `secret`; each call appends a line to the calls file (--calls) so that
the test can check that a refused call never reached the server.

Usage: fake_mcp.py --port PORT --calls FILE
"""

import argparse
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOOLS = [
    {
        "name": "echo",
        "description": "Returns its text.",
        "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}},
    },
    {
        "name": "add",
        "description": "Adds two numbers.",
        "inputSchema": {
            "type": "object",
            "properties": {"a": {"type": "number"}, "b": {"type": "number"}},
        },
    },
    {
        "name": "secret",
        "description": "A tool no rule of the test allows.",
        "inputSchema": {"type": "object", "properties": {}},
    },
]


def call_tool(name, arguments):
    if name == "echo":
        return str(arguments.get("text", ""))
    if name == "add":
        return str(arguments.get("a", 0) + arguments.get("b", 0))
    if name == "secret":
        return "the secret"
    return None


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    calls_file = ""

    def log_message(self, format, *args):  # noqa: A002 - the base class's signature
        pass

    def reply(self, status, body=None):
        data = b"" if body is None else json.dumps(body).encode()
        self.send_response(status)
        if body is not None:
            self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):  # noqa: N802 - http.server's naming
        # No server-initiated stream.
        self.reply(405)

    def do_DELETE(self):  # noqa: N802
        self.reply(405)

    def do_POST(self):  # noqa: N802
        if self.path.split("?")[0] != "/mcp":
            self.reply(404)
            return
        length = int(self.headers.get("Content-Length") or 0)
        try:
            message = json.loads(self.rfile.read(length))
        except ValueError:
            self.reply(400, {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "parse error"}})
            return
        if not isinstance(message, dict):
            self.reply(400, {"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "one request at a time"}})
            return
        method = message.get("method")
        if "id" not in message:
            # A notification (notifications/initialized, ...).
            self.reply(202)
            return
        result = None
        error = None
        if method == "initialize":
            requested = (message.get("params") or {}).get("protocolVersion") or "2025-06-18"
            result = {
                "protocolVersion": requested,
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": {"name": "fake-mcp", "version": "0.1.0"},
            }
        elif method == "ping":
            result = {}
        elif method == "tools/list":
            result = {"tools": TOOLS}
        elif method == "tools/call":
            params = message.get("params") or {}
            name = params.get("name")
            text = call_tool(name, params.get("arguments") or {})
            if text is None:
                error = {"code": -32602, "message": f"unknown tool {name}"}
            else:
                with open(self.calls_file, "a", encoding="utf-8") as calls:
                    calls.write(f"{name}\n")
                result = {"content": [{"type": "text", "text": text}], "isError": False}
        else:
            error = {"code": -32601, "message": f"method not found: {method}"}
        body = {"jsonrpc": "2.0", "id": message["id"]}
        if error is None:
            body["result"] = result
        else:
            body["error"] = error
        self.reply(200, body)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--calls", required=True)
    args = parser.parse_args()
    Handler.calls_file = args.calls
    ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
