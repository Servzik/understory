"""K9 lab gateway replica: rate-limits one customer and answers 200 (admitted) or 429 (limited).
usage: gateway.py NAME MODE LIMIT REPLICAS [COUNTER_HOST]
  local_full   a token bucket of LIMIT a second on this replica
  local_split  a token bucket of LIMIT / REPLICAS a second on this replica
  shared_open  ask the counter service; if it cannot answer within 50 ms, admit (fail open)
  shared_closed  the same, but refuse when the counter cannot answer (fail closed)"""
import http.client, http.server, sys, threading, time

name, mode, limit, replicas = sys.argv[1], sys.argv[2], float(sys.argv[3]), int(sys.argv[4])
counter = sys.argv[5] if len(sys.argv) > 5 else None
rate = limit if mode == "local_full" else limit / replicas
tokens, last, lock = rate, time.time(), threading.Lock()
# resolve the counter once: the 50 ms timeout below covers connecting, not a DNS lookup, and a lookup of a name that
# no longer resolves can hang far longer (the first version of this lab did exactly that)
import socket
COUNTER_IP = socket.gethostbyname(counter) if counter and mode.startswith("shared") else None


def bucket():
    global tokens, last
    with lock:
        now = time.time(); tokens = min(rate, tokens + (now - last) * rate); last = now
        if tokens >= 1:
            tokens -= 1; return True
        return False


def shared():
    try:
        c = http.client.HTTPConnection(COUNTER_IP, 8090, timeout=0.05)
        c.request("GET", "/hit?key=customer-1&limit=%d" % int(limit)); r = c.getresponse(); r.read(); c.close()
        return r.status == 200
    except Exception:
        return mode == "shared_open"


class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        ok = bucket() if mode.startswith("local") else shared()
        body = name.encode()
        self.send_response(200 if ok else 429); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

    def log_message(self, *a):
        pass


http.server.ThreadingHTTPServer(("", 8080), H).serve_forever()
