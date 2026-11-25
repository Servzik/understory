"""The G11 drill's service: a checkout endpoint whose failures the lab can switch on in two different ways.

GET /checkout            the user-facing request. It fails (HTTP 500) for every third request while version "v2"
                         is deployed ("bad version"), and for every second request while the recommendations
                         dependency is failing and the recommendations feature is on ("recommendations dependency
                         error"). Failures are immediate: the drill simulates errors, not slow dependencies.
GET /metrics             Prometheus text format: http_requests_total{route, code}, app_info{version},
                         app_feature_enabled{feature}
GET /admin/deploy?version=V, /admin/dependency?fail=0|1, /admin/feature?on=0|1
                         change the state and append an event (time, type, details) to the change log; a deploy of
                         the version already running changes nothing and is not logged
GET /events              the change log, JSON lines (what a responder reads as "recent changes")
GET /errors              error messages with counts and first and last time (the evidence a postmortem keeps)
GET /now                 this container's clock
"""
import json, threading, time, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

L = threading.Lock()
S = {"version": "v1", "dep_fail": False, "feature": True, "n": 0}
COUNTS = {200: 0, 500: 0}   # code -> requests; both codes exported from the start (no missing series)
EVENTS = []          # change log
ERRORS = {}          # message -> [count, first, last]


def event(kind, **kw):
    EVENTS.append(dict(t=time.time(), type=kind, **kw))


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, code, body, ctype="text/plain"):
        b = body.encode()
        self.send_response(code); self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)

    def do_GET(self):
        u = urllib.parse.urlparse(self.path); q = dict(urllib.parse.parse_qsl(u.query))
        with L:
            if u.path == "/checkout":
                S["n"] += 1; n = S["n"]; msg = None
                if S["version"] == "v2" and n % 3 == 0:
                    msg = "bad version: price lookup returned None"
                elif S["dep_fail"] and S["feature"] and n % 2 == 0:
                    msg = "recommendations dependency error: HTTP 503 from recommendations"
                code = 500 if msg else 200
                COUNTS[code] = COUNTS.get(code, 0) + 1
                if msg:
                    e = ERRORS.setdefault(msg, [0, time.time(), 0]); e[0] += 1; e[2] = time.time()
                return self.reply(code, msg or "ok")
            if u.path == "/metrics":
                out = ["# TYPE http_requests_total counter"]
                out += ['http_requests_total{route="/checkout",code="%d"} %d' % (c, v) for c, v in sorted(COUNTS.items())]
                out += ["# TYPE app_info gauge", 'app_info{version="%s"} 1' % S["version"],
                        "# TYPE app_feature_enabled gauge",
                        'app_feature_enabled{feature="recommendations"} %d' % S["feature"]]
                return self.reply(200, "\n".join(out) + "\n", "text/plain; version=0.0.4")
            if u.path == "/admin/deploy":
                old = S["version"]; S["version"] = q["version"]
                if old != q["version"]:
                    event("deploy", frm=old, to=q["version"])
                return self.reply(200, "deployed %s (was %s)" % (q["version"], old))
            if u.path == "/admin/dependency":
                S["dep_fail"] = q.get("fail") == "1"; event("dependency", fail=S["dep_fail"])
                return self.reply(200, "dependency failing: %s" % S["dep_fail"])
            if u.path == "/admin/feature":
                S["feature"] = q.get("on") == "1"; event("feature", feature="recommendations", on=S["feature"])
                return self.reply(200, "recommendations on: %s" % S["feature"])
            if u.path == "/events":
                return self.reply(200, "".join(json.dumps(e) + "\n" for e in EVENTS), "application/x-ndjson")
            if u.path == "/errors":
                return self.reply(200, json.dumps({m: {"count": v[0], "first": v[1], "last": v[2]} for m, v in ERRORS.items()}),
                                  "application/json")
            if u.path == "/now":
                return self.reply(200, "%.3f" % time.time())
        self.reply(404, "not found")


ThreadingHTTPServer(("0.0.0.0", 8080), H).serve_forever()
