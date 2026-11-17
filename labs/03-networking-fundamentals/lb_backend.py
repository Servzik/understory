"""Tiny backend for the A15 lab.

Usage: lb_backend.py NAME PORT [--delay SECONDS] [--drop-after-request] [--proxy-protocol]

HTTP mode (default): HTTP/1.1 with keep-alive. Every response body is "NAME\n"; the response header
X-Seen-Peer reports the TCP peer the backend saw and X-Seen-XFF the X-Forwarded-For header it received.
/health answers 200. --delay adds a fixed delay to every request except /health.
--drop-after-request reads the request, then closes the connection without answering (to make a
proxy see a failure after it has sent the request).
--proxy-protocol: raw TCP mode that reads a PROXY protocol v1 line, then answers one HTTP request,
reporting the PROXY line in X-Seen-Proxy.
"""
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

name, port = sys.argv[1], int(sys.argv[2])
args = sys.argv[3:]
delay = float(args[args.index("--delay") + 1]) if "--delay" in args else 0.0
drop = "--drop-after-request" in args
proxy = "--proxy-protocol" in args


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *a):  # one line per request on stdout
        print(f"{name} {self.command} {self.path} peer={self.client_address[0]} "
              f"xff={self.headers.get('X-Forwarded-For', '-')}", flush=True)

    def _answer(self):
        if self.path != "/health":
            if drop:
                print(f"{name} {self.command} {self.path} dropped without answering", flush=True)
                self.close_connection = True
                self.connection.shutdown(socket.SHUT_RDWR)
                return
            if delay:
                time.sleep(delay)
        body = f"{name}\n".encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Seen-Peer", self.client_address[0])
        self.send_header("X-Seen-XFF", self.headers.get("X-Forwarded-For", "-"))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self._answer()

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0") or 0)
        if n:
            self.rfile.read(n)
        self._answer()


def proxy_conn(c):
    with c:
        f = c.makefile("rb")
        first = f.readline().decode(errors="replace").strip()
        while True:  # skip the HTTP request headers
            line = f.readline()
            if not line or line in (b"\r\n", b"\n"):
                break
        body = f"{name}\n".encode()
        c.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: " + str(len(body)).encode()
                  + b"\r\nX-Seen-Proxy: " + first.encode() + b"\r\n\r\n" + body)
        print(f"{name} proxy-line: {first}", flush=True)


if proxy:
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("0.0.0.0", port))
    s.listen(64)
    while True:
        conn, _ = s.accept()
        threading.Thread(target=proxy_conn, args=(conn,), daemon=True).start()
else:
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()
