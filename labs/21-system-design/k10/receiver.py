"""K10 lab webhook receiver: logs every notification as one JSON line: time, path (which setup), sender address,
alert names and status. usage: receiver.py PORT LOGFILE"""
import http.server, json, sys, time

log = open(sys.argv[2], "a", buffering=1)


class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        log.write(json.dumps({"t": time.time(), "path": self.path, "from": self.client_address[0],
                              "status": body.get("status"), "alerts": [a["labels"].get("alertname") for a in body.get("alerts", [])]}) + "\n")
        self.send_response(200); self.send_header("Content-Length", "0"); self.end_headers()

    def log_message(self, *a):
        pass


http.server.ThreadingHTTPServer(("", int(sys.argv[1])), H).serve_forever()
