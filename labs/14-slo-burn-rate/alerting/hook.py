"""A webhook receiver for the G10 lab, which also keeps the lab's clock and drives its flapping stimulus.

POST (any path): an Alertmanager notification, kept in memory as one record: receive time, receiver path, status,
group labels, and each alert's name, status, labels, start and end, with the start and end as epoch seconds.
GET /notes: all records as JSON lines (read over HTTP rather than from a bind-mounted file, which Docker Desktop on
Windows can show half-written). GET /now: this container's clock, so that every time window the lab uses comes
from the same clock as the receive times. GET /flap?url=...&on=6&off=6&n=5: in a background thread, switch the
exporter's flag on and off at fixed deadlines (the timing does not depend on the host starting a process)."""
import datetime, json, re, threading, time, urllib.parse, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

NOTES, LOCK = [], threading.Lock()


def ts(s):
    """RFC 3339 with up to nanoseconds (Alertmanager's format) to epoch seconds; None for a zero or missing time."""
    m = re.match(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d+))?(Z|[+-]\d\d:\d\d)$", s or "")
    if not m or m.group(1).startswith("0001"):
        return None
    base = datetime.datetime.fromisoformat(m.group(1) + m.group(3).replace("Z", "+00:00"))
    return base.timestamp() + float("0." + (m.group(2) or "0"))


def flap(url, on, off, n):
    """Flag on for `on` seconds, off for `off` seconds, n times, against absolute deadlines."""
    t = time.time()
    for _ in range(n):
        for state, length in ((1, on), (0, off)):
            urllib.request.urlopen("%s/flag?on=%d" % (url, state), timeout=5).read()
            t += length
            time.sleep(max(0.0, t - time.time()))


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))) or b"{}")
        rec = {"t": time.time(), "path": self.path, "status": body.get("status"), "group": body.get("groupLabels", {}),
               "alerts": [{"name": a["labels"].get("alertname"), "status": a.get("status"), "labels": a["labels"],
                           "startsAt": a.get("startsAt"), "endsAt": a.get("endsAt"),
                           "start": ts(a.get("startsAt")), "end": ts(a.get("endsAt"))}
                          for a in body.get("alerts", [])]}
        with LOCK:
            NOTES.append(rec)
        self.send_response(200); self.end_headers()

    def reply(self, out, ctype="text/plain"):
        self.send_response(200); self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)

    def do_GET(self):
        u = urllib.parse.urlparse(self.path); q = dict(urllib.parse.parse_qsl(u.query))
        if u.path == "/now":
            return self.reply(("%.3f" % time.time()).encode())
        if u.path == "/flap":
            threading.Thread(target=flap, args=(q["url"], float(q.get("on", 6)), float(q.get("off", 6)),
                                                int(q.get("n", 5))), daemon=True).start()
            return self.reply(b"started")
        with LOCK:
            out = "".join(json.dumps(r) + "\n" for r in NOTES).encode()
        self.reply(out, "application/x-ndjson")


ThreadingHTTPServer(("0.0.0.0", 9000), H).serve_forever()
