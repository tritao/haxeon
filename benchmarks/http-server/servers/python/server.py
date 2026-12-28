"""The benchmark's server on Python's own http.server. It answers each connection on a thread; the GIL runs one at a time."""

import json
import os
import re
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

FILE = sys.argv[1]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True
    wbufsize = -1  # One write for a small response's headers and body.

    def log_message(self, *_):
        pass

    def text(self, status, body, kind="text/plain; charset=utf-8"):
        data = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        target = urlsplit(self.path)
        if target.path == "/plaintext":
            self.text(200, "Hello, World!")
        elif target.path == "/json":
            name = parse_qs(target.query).get("name", [""])[0]
            greeting = {"message": "Hello, World!", "name": name, "id": self.headers.get("X-Request-Id", "")}
            self.text(200, json.dumps(greeting, separators=(",", ":")), "application/json")
        elif target.path == "/file":
            self.send_file()
        elif target.path == "/events":
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            self.wfile.write(b"data: ready\n\n")
            self.wfile.flush()
            threading.Event().wait()
        else:
            self.text(404, "not found")

    def do_POST(self):
        left = int(self.headers["Content-Length"])
        size = total = 0
        while left > 0:
            chunk = self.rfile.read1(min(left, 65536))
            if not chunk:
                return
            left -= len(chunk)
            size += len(chunk)
            total = (total + sum(chunk)) & 0x7FFFFFFF
        self.text(200, f"{size}:{total}")

    def send_file(self):
        with open(FILE, "rb") as file:
            size = os.fstat(file.fileno()).st_size
            wanted = re.fullmatch(r"bytes=(\d+)-(\d*)", self.headers.get("Range", ""))
            start = int(wanted[1]) if wanted else 0
            end = int(wanted[2]) + 1 if wanted and wanted[2] else size
            self.send_response(206 if wanted else 200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(end - start))
            if wanted:
                self.send_header("Content-Range", f"bytes {start}-{end - 1}/{size}")
            self.end_headers()
            self.wfile.flush()
            self.connection.sendfile(file, start, end - start)


class Server(ThreadingHTTPServer):
    request_queue_size = 512


server = Server(("127.0.0.1", 0), Handler)
print(f"PORT {server.server_port}", flush=True)
server.serve_forever()
