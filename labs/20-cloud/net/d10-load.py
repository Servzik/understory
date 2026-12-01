"""D10 lab load generator: open loop (requests start on schedule whatever the latency), RATE requests a second for
SECONDS, each with a 3 s timeout. At LOSS_AT seconds it takes one "zone" away abruptly through HAProxy's runtime API
(LB host, port 9999): its in-flight requests are cut and it gets no new ones, as when an AZ disappears (the time a real
load balancer needs to notice is left to D6 and D7). Prints one JSON summary per phase: before the loss (from 1 s),
during it (in-flight requests cut), and after it (from LOSS_AT + SETTLE to the end).
usage: d10-load.py URL RATE SECONDS LOSS_AT SETTLE LB SERVER"""
import json, socket, sys, threading, time, urllib.error, urllib.request

url, rate, secs, loss_at, settle = sys.argv[1], float(sys.argv[2]), float(sys.argv[3]), float(sys.argv[4]), float(sys.argv[5])
lb, server = sys.argv[6], sys.argv[7]
res, lock = [], threading.Lock()


def one(t_sched):
    t0 = time.time()
    try:
        with urllib.request.urlopen(url, timeout=3) as r:
            r.read(); code = r.status
    except urllib.error.HTTPError as e:
        code = e.code
    except Exception:
        code = 0
    with lock:
        res.append((t_sched, code, time.time() - t0))


def admin(cmd):
    with socket.create_connection((lb, 9999), timeout=2) as c:
        c.sendall((cmd + chr(10)).encode()); c.recv(4096)


start = time.time(); n = int(rate * secs); threads = []; lost = False
for i in range(n):
    t_s = start + i / rate
    if not lost and t_s - start >= loss_at:
        admin("set server %s state maint" % server); admin("shutdown sessions server %s" % server); lost = True
    d = t_s - time.time()
    if d > 0:
        time.sleep(d)
    th = threading.Thread(target=one, args=(t_s - start,), daemon=True); th.start(); threads.append(th)
for th in threads:
    th.join(10)


def phase(name, lo, hi):
    xs = [(c, l) for t, c, l in res if lo <= t < hi]
    ok = sorted(l for c, l in xs if c == 200)
    p = lambda q: round(ok[min(len(ok) - 1, int(q * len(ok)))], 3) if ok else None
    print(json.dumps({"phase": name, "requests": len(xs), "ok": len(ok), "ok_share": round(len(ok) / len(xs), 3) if xs else None,
                      "errors": {str(c): sum(1 for cc, _ in xs if cc == c) for c in sorted({c for c, _ in xs if c != 200})},
                      "p50": p(0.5), "p99": p(0.99)}), flush=True)


phase("before", 1, loss_at - 0.2)
phase("during", loss_at - 0.2, loss_at + settle)
phase("after", loss_at + settle, secs)
