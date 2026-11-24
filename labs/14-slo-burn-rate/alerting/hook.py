"""A webhook receiver for the G10 lab. Every Alertmanager notification (POST) is kept in memory as one record:
receive time, receiver path, status, group labels, and each alert's name, status, labels, start and end (and its
duration once resolved). GET /notes returns all records as JSON lines (the lab reads them over HTTP rather
than through a bind-mounted file, which Docker Desktop on Windows can show half-written)."""
import datetime, json, re, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

NOTES, LOCK = [], threading.Lock()


def ts(s):
    """RFC 3339 with up to nanoseconds (Alertmanager's format) to epoch seconds."""
    m = re.match(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d+))?(Z|[+-]\d\d:\d\d)$", s)
    base = datetime.datetime.fromisoformat(m.group(1) + (m.group(3).replace("Z", "+00:00")))
    return base.timestamp() + float("0." + (m.group(2) or "0"))


def dur(a):
    """Seconds from an alert's start to its end, for a resolved alert."""
    try:
        return round(ts(a["endsAt"]) - ts(a["startsAt"]), 1)
    except (KeyError, TypeError, AttributeError, ValueError):
        return None


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))) or b"{}")
        rec = {"t": time.time(), "path": self.path, "status": body.get("status"), "group": body.get("groupLabels", {}),
               "alerts": [{"name": a["labels"].get("alertname"), "status": a.get("status"), "labels": a["labels"],
                           "startsAt": a.get("startsAt"), "endsAt": a.get("endsAt"),
                           "dur": dur(a) if a.get("status") == "resolved" else None}
                          for a in body.get("alerts", [])]}
        with LOCK:
            NOTES.append(rec)
        self.send_response(200); self.end_headers()

    def do_GET(self):
        with LOCK:
            out = "".join(json.dumps(r) + "\n" for r in NOTES).encode()
        self.send_response(200); self.send_header("Content-Type", "application/x-ndjson")
        self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)


ThreadingHTTPServer(("0.0.0.0", 9000), H).serve_forever()
