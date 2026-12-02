"""E9: an HTTP server whose version and error rate come from the environment (standard library only).
GET /        200 "version V" or, with probability ERROR_RATE, 500
GET /healthz 200 (so a bad version still passes its readiness probe, as bad releases usually do)
"""
import os, random
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
VERSION = os.environ.get('VERSION', 'v1'); RATE = float(os.environ.get('ERROR_RATE', '0'))

class H(BaseHTTPRequestHandler):
    def do_GET(self):
        bad = self.path != '/healthz' and random.random() < RATE
        body = ('error from %s\n' if bad else 'version %s\n') % VERSION
        self.send_response(500 if bad else 200); self.send_header('Content-Length', str(len(body))); self.end_headers()
        self.wfile.write(body.encode())
    def log_message(self, *a): pass

ThreadingHTTPServer(('0.0.0.0', 8080), H).serve_forever()
