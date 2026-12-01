"""D10 lab backend: one "Availability Zone" worth of capacity. Each request takes SERVICE seconds of work; HAProxy
limits each backend to MAXCONN concurrent requests, so a backend serves at most MAXCONN / SERVICE requests a second.
usage: d10-backend.py NAME SERVICE_SECONDS"""
import sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

NAME, SERVICE = sys.argv[1], float(sys.argv[2])


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def do_GET(self):
        if self.path != "/healthz":
            time.sleep(SERVICE)
        b = NAME.encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)


ThreadingHTTPServer(("0.0.0.0", 8080), H).serve_forever()
