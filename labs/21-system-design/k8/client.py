"""K8 lab client: CONNS keep-alive connections each sending requests back to back for SECONDS; at SCALE_AT seconds it
enables backends c and d in BACKEND through HAProxy's runtime API; with MAX_AGE > 0 each connection is closed and
reopened after MAX_AGE seconds (a client-side maximum connection age). Prints the share of responses from c and d in
the last third of the run, and per 5-second window.
usage: client.py HOST PORT BACKEND CONNS SECONDS SCALE_AT MAX_AGE"""
import http.client, json, socket, sys, threading, time

host, port, backend = sys.argv[1], int(sys.argv[2]), sys.argv[3]
conns, secs, scale_at, max_age = int(sys.argv[4]), float(sys.argv[5]), float(sys.argv[6]), float(sys.argv[7])
res, lock = [], threading.Lock()
t0 = time.time()


def admin(cmd):
    with socket.create_connection((host, 9999), timeout=2) as c:
        c.sendall((cmd + chr(10)).encode()); c.recv(4096)


def worker():
    opened = time.time(); c = http.client.HTTPConnection(host, port, timeout=5)
    while time.time() - t0 < secs:
        if max_age > 0 and time.time() - opened > max_age:
            c.close(); c = http.client.HTTPConnection(host, port, timeout=5); opened = time.time()
        try:
            c.request("GET", "/"); name = c.getresponse().read().decode()
        except Exception:
            c.close(); c = http.client.HTTPConnection(host, port, timeout=5); opened = time.time(); name = "error"
        with lock:
            res.append((time.time() - t0, name))
        time.sleep(0.01)


for s in ("c", "d"):
    admin("set server %s/%s state maint" % (backend, s))
ths = [threading.Thread(target=worker, daemon=True) for _ in range(conns)]
for t in ths:
    t.start()
time.sleep(scale_at)
for s in ("c", "d"):
    admin("set server %s/%s state ready" % (backend, s))
for t in ths:
    t.join()
last = [n for t, n in res if t >= secs * 2 / 3]
windows = []
for w in range(0, int(secs), 5):
    xs = [n for t, n in res if w <= t < w + 5]
    windows.append(round(sum(1 for n in xs if n in ("c", "d")) / len(xs), 2) if xs else None)
print(json.dumps({"backend": backend, "max_age": max_age, "requests": len(res), "errors": sum(1 for _, n in res if n == "error"),
                  "new_share_last_third": round(sum(1 for n in last if n in ("c", "d")) / len(last), 3),
                  "by_backend_last_third": {k: sum(1 for n in last if n == k) for k in "abcd"},
                  "new_share_per_5s": windows}))
