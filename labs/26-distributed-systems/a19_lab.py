"""A19: run the three parts and print JSON. Runs in a python:slim container on a network with one etcd; see run-a19.sh."""
import http.server
import json
import os
import random
import signal
import socket
import subprocess
import sys
import threading
import time

ETCD = sys.argv[1]
out = {}


# ---------------------------------------------------------------- Part 1: a lease, a frozen holder, a fencing token
class Store(http.server.BaseHTTPRequestHandler):
    """Two copies of one value. /plain takes every write. /fenced remembers the largest token and refuses smaller ones."""
    plain, fenced, top = [], [], 0

    def do_POST(self):
        w = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        ok = True
        if self.path == "/plain":
            Store.plain.append(w["who"])
        elif w["token"] >= Store.top:
            Store.top = w["token"]
            Store.fenced.append(w["who"])
        else:
            ok = False
        body = json.dumps({"accepted": ok}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Store)
threading.Thread(target=srv.serve_forever, daemon=True).start()
url = "http://127.0.0.1:%d" % srv.server_address[1]
TTL, FREEZE = 3, 8
lines = []


def start(name, work):
    p = subprocess.Popen([sys.executable, "-u", os.path.join(os.path.dirname(os.path.abspath(__file__)), "a19_worker.py"),
                          name, ETCD, url, str(TTL), str(work)], stdout=subprocess.PIPE, text=True)
    t = threading.Thread(target=lambda: lines.extend(json.loads(l) for l in p.stdout))
    t.start()
    return p, t


def wait_for(name, event):
    end = time.time() + 30
    while time.time() < end:
        for l in list(lines):
            if l["who"] == name and l["event"] == event:
                return l
        time.sleep(0.02)
    raise SystemExit(f"never saw {name} {event}: {lines}")


a, ta = start("A", 2)
wait_for("A", "locked")
b, tb = start("B", 1)
time.sleep(0.5)
os.kill(a.pid, signal.SIGSTOP)
frozen = time.time()
time.sleep(FREEZE)
os.kill(a.pid, signal.SIGCONT)
for p, t in ((a, ta), (b, tb)):
    p.wait()
    t.join()
get = lambda who, ev: [l for l in lines if l["who"] == who and l["event"] == ev]
out["fencing"] = {"lease_ttl_s": TTL, "frozen_s": FREEZE, "token_a": get("A", "locked")[0]["token"],
                  "token_b": get("B", "locked")[0]["token"], "b_locked_after_freeze_s": round(get("B", "locked")[0]["t"] - frozen, 1),
                  "writes": [{k: l[k] for k in ("who", "store", "accepted")} for l in sorted(lines, key=lambda l: l["t"]) if l["event"] == "wrote"],
                  "plain_order": Store.plain, "fenced_order": Store.fenced}

# ---------------------------------------------------------------- Part 2: slow or dead? (simulated, seeded)
# 200 healthy workers send a heartbeat every second for an hour. Now and then one pauses (garbage collection, a slow disk,
# a busy host): exponential pauses with a 2 s mean, about six an hour each. How often does each timeout call one dead?
rng, pauses, gaps = random.Random(19), 0, []
for w in range(200):
    t = last = 0.0
    while t < 3600:
        t += 1.0
        if rng.random() < 6 / 3600:
            t += rng.expovariate(1 / 2.0)
            pauses += 1
        gaps.append(t - last)
        last = t
out["detector"] = {"workers": 200, "hours": 1, "pauses": pauses, "longest_gap_s": round(max(gaps), 1),
                   "false_alarms": {str(k): sum(g > k for g in gaps) for k in (1.5, 3, 5, 10, 20, 30)}}

# ---------------------------------------------------------------- Part 3a: backpressure in TCP (measured, loopback)
lst = socket.create_server(("127.0.0.1", 0))
tx = socket.create_connection(lst.getsockname())
rx, _ = lst.accept()
tx.setblocking(False)


def push():
    n = 0
    idle = time.time()
    while time.time() - idle < 0.5:
        try:
            n += tx.send(b"x" * 65536)
            idle = time.time()
        except BlockingIOError:
            time.sleep(0.005)
    return n


first = push()                                       # nobody reads: how much is accepted before send() would block?
got = 0
while got < first:
    got += len(rx.recv(1 << 20))
out["tcp"] = {"accepted_with_no_reader_bytes": first, "accepted_after_it_was_read_bytes": push()}


# ---------------------------------------------------------------- Part 3b: queue policies under overload (simulated)
def queue(policy, limit, seconds=60, arrive=150, serve=100, patience=2.0):
    """Arrivals at 1.5x what the server can do. A client gives up after `patience` seconds, but the server does not know
    that and still does the work. Virtual time, one server, no randomness."""
    q, t, done, wasted, refused, worst, free = [], 0.0, 0, 0, 0, 0.0, 0.0
    n = int(seconds * arrive)
    head = 0
    for i in range(n):
        now = i / arrive
        while head < len(q) and max(free, q[head]) + 1 / serve <= now:
            free = max(free, q[head]) + 1 / serve
            wait = free - q[head]
            head += 1
            done, wasted, worst = done + (wait <= patience), wasted + (wait > patience), max(worst, wait)
        if policy == "reject" and len(q) - head >= limit:
            refused += 1
        else:
            q.append(now)
    return {"answered_in_time_per_s": round(done / seconds, 1), "wasted_work_per_s": round(wasted / seconds, 1),
            "refused_per_s": round(refused / seconds, 1), "longest_wait_s": round(worst, 2), "left_in_queue": len(q) - head}


out["queue"] = {"unbounded": queue("none", 0), "bounded_100": queue("reject", 100), "bounded_300": queue("reject", 300)}
print(json.dumps(out))
