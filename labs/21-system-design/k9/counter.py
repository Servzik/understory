"""K9 lab counter service: fixed one-second windows per key. GET /hit?key=K&limit=L -> 200 "allow" or 429 "deny".
usage: counter.py PORT"""
import http.server, sys, threading, time, urllib.parse

lock = threading.Lock(); counts = {}


class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
        key, limit = q["key"][0], int(q["limit"][0]); w = int(time.time())
        with lock:
            n = counts.get((key, w), 0) + 1; counts[(key, w)] = n
            for k in [k for k in counts if k[1] < w - 2]:
                del counts[k]
        ok = n <= limit; body = b"allow" if ok else b"deny"
        self.send_response(200 if ok else 429); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

    def log_message(self, *a):
        pass


http.server.ThreadingHTTPServer(("", int(sys.argv[1])), H).serve_forever()
