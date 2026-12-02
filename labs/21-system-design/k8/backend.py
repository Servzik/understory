"""K8 lab backend: HTTP/1.1 with keep-alive; answers every request with its own name. usage: backend.py NAME PORT"""
import http.server, sys

NAME = sys.argv[1].encode()


class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        self.send_response(200); self.send_header("Content-Length", str(len(NAME))); self.end_headers(); self.wfile.write(NAME)

    def log_message(self, *a):
        pass


http.server.ThreadingHTTPServer(("", int(sys.argv[2])), H).serve_forever()
