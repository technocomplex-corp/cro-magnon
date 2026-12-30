#!/usr/bin/env python3
"""A stand-in for the API server's service account issuer discovery, for the JWKS fetcher of the
agent gateway's test (docs/agent-gateway.md#tests): /.well-known/openid-configuration and
/openid/v1/jwks over HTTPS, for a bearer token only, as the API server serves them. It serves the
JWKS file given, read again at each request, so that the test can rotate the keys.

Usage: fake_api.py --port PORT --cert CERT --key KEY --issuer ISSUER --jwks FILE --token TOKEN
"""

import argparse
import json
import ssl
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def main():
    parser = argparse.ArgumentParser()
    for name in ("cert", "key", "issuer", "jwks", "token"):
        parser.add_argument(f"--{name}", required=True)
    parser.add_argument("--port", type=int, required=True)
    args = parser.parse_args()

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, format, *a):  # noqa: A002 - the base class's signature
            pass

        def do_GET(self):  # noqa: N802 - http.server's naming
            if self.headers.get("Authorization") != f"Bearer {args.token}":
                self.send_response(401)
                self.end_headers()
                return
            if self.path == "/.well-known/openid-configuration":
                body = json.dumps({"issuer": args.issuer, "jwks_uri": f"{args.issuer}/openid/v1/jwks"}).encode()
            elif self.path == "/openid/v1/jwks":
                with open(args.jwks, "rb") as f:
                    body = f.read()
            else:
                self.send_response(404)
                self.end_headers()
                return
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(args.cert, args.key)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
