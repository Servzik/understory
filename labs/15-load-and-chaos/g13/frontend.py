"""G13 frontend: GET / calls the backend with a 500 ms timeout; 200 on success, 504 on timeout, 502 on other errors."""
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

class H(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/healthz':
            code = 200
        else:
            try:
                urllib.request.urlopen('http://backend:8080/echo', timeout=0.5).read(); code = 200
            except TimeoutError:
                code = 504
            except Exception as e:
                code = 504 if 'timed out' in str(e) else 502
        self.send_response(code); self.send_header('Content-Length', '0'); self.end_headers()
    def log_message(self, *a): pass

ThreadingHTTPServer(('0.0.0.0', 8080), H).serve_forever()
