"""The G11 drill's users: GET /checkout 20 times a second against fixed deadlines, recording every result.

The client's record is the ground truth for impact: Prometheus's numbers are compared with it.
GET /results?since=T&until=T   {"total", "failed", "first_fail", "last_fail", "timeouts"} for requests sent in the window
GET /now                       this container's clock
"""
import json, os, threading, time, urllib.error, urllib.parse, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TARGET = os.environ.get("TARGET", "http://g11-app:8080/checkout")
RATE = float(os.environ.get("RATE", "20"))
L = threading.Lock()
R = []               # (send time, HTTP status or 0 for a timeout or connection error)


def run():
    t = time.time()
    while True:
        sent = time.time()
        try:
            with urllib.request.urlopen(TARGET, timeout=2) as r:
                code = r.status
        except urllib.error.HTTPError as e:
            code = e.code
        except Exception:
            code = 0
        with L:
            R.append((sent, code))
        t += 1.0 / RATE
        time.sleep(max(0.0, t - time.time()))


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, body, ctype="application/json"):
        b = body.encode()
        self.send_response(200); self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)

    def do_GET(self):
        u = urllib.parse.urlparse(self.path); q = dict(urllib.parse.parse_qsl(u.query))
        if u.path == "/now":
            return self.reply("%.3f" % time.time(), "text/plain")
        since, until = float(q.get("since", 0)), float(q.get("until", 1e12))
        with L:
            w = [(t, c) for t, c in R if since <= t < until]
        bad = [t for t, c in w if c != 200]
        self.reply(json.dumps({"total": len(w), "failed": len(bad), "first_fail": min(bad) if bad else None,
                               "last_fail": max(bad) if bad else None, "timeouts": sum(1 for _, c in w if c == 0)}))


threading.Thread(target=run, daemon=True).start()
ThreadingHTTPServer(("0.0.0.0", 9100), H).serve_forever()
