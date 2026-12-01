"""K4 lab exporter: serves N series of one counter on /metrics; GET /set?n=N changes N (a cardinality explosion).
usage: exporter.py PORT N"""
import http.server, sys, urllib.parse

N = [int(sys.argv[2])]


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        if u.path == "/set":
            N[0] = int(urllib.parse.parse_qs(u.query)["n"][0]); body = b"ok\n"
        else:
            body = "".join('k4_requests_total{path="/p%d"} %d\n' % (i, i) for i in range(N[0])).encode()
        self.send_response(200); self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

    def log_message(self, *a):
        pass


http.server.ThreadingHTTPServer(("", int(sys.argv[1])), H).serve_forever()
