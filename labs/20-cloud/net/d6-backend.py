"""D6 lab backend (Python standard library only), one per container. Ports:
  8080  HTTP:  /ok (200, names itself, the peer address and X-Forwarded-For), /slow?s=N (sleeps N seconds, then 200),
               /reset (closes the connection with a TCP reset, no response), /garbage (an invalid HTTP response),
               /healthz (200, or 503 while the file /tmp/health says "down")
  9100  TCP:   answers "NAME peer=ADDRESS" and closes
  9101  TCP:   expects a PROXY protocol v2 header first; answers "NAME peer=ADDRESS proxied-client=ADDRESS"
usage: d6-backend.py NAME
"""
import socket, struct, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

NAME = sys.argv[1]


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, code, body):
        b = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        u = urlparse(self.path)
        if u.path == "/healthz":
            return self.reply(503 if health() == "down" else 200, NAME + "\n")
        if u.path == "/slow":
            time.sleep(float(parse_qs(u.query).get("s", ["1"])[0]))
            return self.reply(200, "%s slow done\n" % NAME)
        if u.path == "/reset":
            self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            self.connection.close()
            self.close_connection = True
            return
        if u.path == "/garbage":
            self.wfile.write(b"this is not HTTP\r\n\r\n")
            self.close_connection = True
            return
        self.reply(200, "%s peer=%s xff=%s\n" % (NAME, self.client_address[0], self.headers.get("X-Forwarded-For", "-")))


def health():
    try:
        return open("/tmp/health").read().strip()
    except OSError:
        return "up"


SIG = b"\r\n\r\n\x00\r\nQUIT\n"


def tcp(port, proxy):
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("0.0.0.0", port)); s.listen(64)
    while True:
        c, (peer, _) = s.accept()
        try:
            extra = ""
            if proxy:
                h = c.recv(16)
                if h[:12] != SIG:
                    c.sendall(b"%s no PROXY v2 header\n" % NAME.encode()); c.close(); continue
                ln = struct.unpack("!H", h[14:16])[0]
                body = b""
                while len(body) < ln:
                    body += c.recv(ln - len(body))
                if h[13] >> 4 == 1:            # AF_INET: src addr, dst addr, src port, dst port
                    extra = " proxied-client=%s" % socket.inet_ntoa(body[0:4])
            c.sendall(("%s peer=%s%s\n" % (NAME, peer, extra)).encode())
        finally:
            c.close()


threading.Thread(target=tcp, args=(9100, False), daemon=True).start()
threading.Thread(target=tcp, args=(9101, True), daemon=True).start()
ThreadingHTTPServer(("0.0.0.0", 8080), H).serve_forever()
