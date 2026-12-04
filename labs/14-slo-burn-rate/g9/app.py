"""G9: the instrumented application (standard library only, no telemetry code).
HTTP on 8080 and HTTPS on 8443 (self-signed); GET /ok -> 200, GET /fail -> 500, GET /items/<id> -> 200.
"""
import ssl, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

class H(BaseHTTPRequestHandler):
    def do_GET(self):
        code = 500 if self.path.startswith('/fail') else 200
        body = b'ok\n' if code == 200 else b'fail\n'
        self.send_response(code); self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass

def serve_tls():
    s = ThreadingHTTPServer(('0.0.0.0', 8443), H)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain('/tls/tls.crt', '/tls/tls.key')
    s.socket = ctx.wrap_socket(s.socket, server_side=True); s.serve_forever()

threading.Thread(target=serve_tls, daemon=True).start()
ThreadingHTTPServer(('0.0.0.0', 8080), H).serve_forever()
