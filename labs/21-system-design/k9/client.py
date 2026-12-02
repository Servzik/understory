"""K9 lab load: RATE requests a second for SECONDS, open loop, new connection per request (so HAProxy balances
each). Prints admitted (200) and limited (429) per second after the first second, and latency of admitted requests.
usage: client.py URL RATE SECONDS"""
import json, sys, threading, time, urllib.error, urllib.request

url, rate, secs = sys.argv[1], float(sys.argv[2]), float(sys.argv[3])
res, lock = [], threading.Lock()


def one(ts):
    t0 = time.time()
    try:
        with urllib.request.urlopen(url, timeout=3) as r:
            r.read(); code = r.status; who = r.headers.get("X-Server", "")
    except urllib.error.HTTPError as e:
        code = e.code
    except Exception:
        code = 0
    with lock:
        res.append((ts, code, time.time() - t0))


start = time.time(); th = []
for i in range(int(rate * secs)):
    ts = start + i / rate; d = ts - time.time()
    if d > 0:
        time.sleep(d)
    t = threading.Thread(target=one, args=(ts - start,), daemon=True); t.start(); th.append(t)
for t in th:
    t.join(5)
xs = [(c, l) for t, c, l in res if t >= 1]
span = secs - 1
lat = sorted(l for c, l in xs if c == 200)
p = lambda q: round(1000 * lat[min(len(lat) - 1, int(q * len(lat)))], 1) if lat else None
print(json.dumps({"offered_per_s": round(len(xs) / span, 1), "admitted_per_s": round(sum(1 for c, _ in xs if c == 200) / span, 1),
                  "limited_per_s": round(sum(1 for c, _ in xs if c == 429) / span, 1), "errors": sum(1 for c, _ in xs if c not in (200, 429)),
                  "p50_ms": p(.5), "p99_ms": p(.99)}))
