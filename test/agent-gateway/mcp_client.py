"""A minimal MCP client over streamable HTTP, for the agent gateway's test (Python's standard
library only). Reads JSON and Server-Sent Events responses."""

import json
import urllib.error
import urllib.request

PROTOCOL_VERSION = "2025-06-18"


class HTTPStatusError(Exception):
    def __init__(self, status, body):
        super().__init__(f"HTTP {status}: {body[:300]}")
        self.status = status
        self.body = body


class Session:
    def __init__(self, url, token=None):
        self.url = url
        self.token = token
        self.session_id = None
        self.next_id = 1

    def _post(self, message):
        headers = {
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
            "MCP-Protocol-Version": PROTOCOL_VERSION,
        }
        if self.token is not None:
            headers["Authorization"] = f"Bearer {self.token}"
        if self.session_id:
            headers["Mcp-Session-Id"] = self.session_id
        request = urllib.request.Request(self.url, data=json.dumps(message).encode(), headers=headers, method="POST")
        try:
            with urllib.request.urlopen(request, timeout=20) as response:
                session_id = response.headers.get("Mcp-Session-Id")
                if session_id:
                    self.session_id = session_id
                content_type = response.headers.get("Content-Type", "")
                body = response.read().decode()
        except urllib.error.HTTPError as error:
            raise HTTPStatusError(error.code, error.read().decode(errors="replace")) from None
        if "id" not in message:
            return None
        if content_type.startswith("text/event-stream"):
            # The response to our request is the event whose data carries our id.
            for event in body.split("\n\n"):
                data = "\n".join(line[5:].lstrip() for line in event.splitlines() if line.startswith("data:"))
                if not data:
                    continue
                parsed = json.loads(data)
                if parsed.get("id") == message["id"]:
                    return parsed
            raise ValueError(f"no response to request {message['id']} in the event stream: {body[:300]}")
        return json.loads(body)

    def request(self, method, params=None):
        message = {"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params or {}}
        self.next_id += 1
        return self._post(message)

    def initialize(self):
        response = self.request(
            "initialize",
            {
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": {},
                "clientInfo": {"name": "agent-gateway-test", "version": "0.1.0"},
            },
        )
        if "error" in response:
            raise ValueError(f"initialize failed: {response['error']}")
        self._post({"jsonrpc": "2.0", "method": "notifications/initialized"})
        return response["result"]

    def tool_names(self):
        response = self.request("tools/list")
        if "error" in response:
            raise ValueError(f"tools/list failed: {response['error']}")
        return sorted(tool["name"] for tool in response["result"]["tools"])

    def call(self, name, arguments=None):
        """The JSON-RPC response of tools/call: a `result` or an `error`."""
        return self.request("tools/call", {"name": name, "arguments": arguments or {}})
