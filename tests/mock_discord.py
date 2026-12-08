#!/usr/bin/env python3
"""A fake Discord API for tests. Records every request; never talks to Discord.

Usage: mock_discord.py WORKDIR USER_ID
  writes WORKDIR/port, appends requests to WORKDIR/requests.jsonl,
  and answers reaction queries from WORKDIR/answer ("yes", "no" or anything else = none).
"""
import json
import os
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

WORK, USER = sys.argv[1], sys.argv[2]
counter = [1000]


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _record(self, body):
        with open(os.path.join(WORK, "requests.jsonl"), "a") as f:
            f.write(json.dumps({"method": self.command, "path": urllib.parse.unquote(self.path),
                                "auth": self.headers.get("Authorization"), "body": body}) + "\n")

    def _reply(self, code, payload=None):
        data = json.dumps(payload).encode() if payload is not None else b""
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n)) if n else None

    def do_POST(self):
        self._record(self._body())
        counter[0] += 1
        self._reply(200, {"id": str(counter[0])})

    def do_PATCH(self):
        self._record(self._body())
        self._reply(200, {})

    def do_PUT(self):
        self._record(None)
        self._reply(204)

    def do_GET(self):
        self._record(None)
        path = urllib.parse.unquote(self.path)
        try:
            answer = open(os.path.join(WORK, "answer")).read().strip()
        except OSError:
            answer = ""
        users = []
        if ("✅" in path and answer == "yes") or ("❌" in path and answer == "no"):
            users = [{"id": "999"}, {"id": USER}]
        self._reply(200, users)


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(os.path.join(WORK, "port"), "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
