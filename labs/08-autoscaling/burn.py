"""C22: an HTTP server that spends a fixed amount of CPU per request (standard library only).

GET /       burn about BURN_MS milliseconds of CPU, then answer "ok"
GET /healthz answer at once
"""
import os, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BURN_MS = float(os.environ.get('BURN_MS', '20'))


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != '/healthz':
            end = time.process_time() + BURN_MS / 1000.0
            x = 0
            while time.process_time() < end:
                x += 1
        body = b'ok\n'
        self.send_response(200)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


ThreadingHTTPServer(('0.0.0.0', 8080), Handler).serve_forever()
