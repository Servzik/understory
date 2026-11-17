"""Load generator for the A15 lab.

Usage: loadgen.py URL TOTAL CONCURRENCY [--keepalive] [--method POST] [--paths N]

Sends TOTAL requests with CONCURRENCY worker threads. Each worker opens a new TCP connection per
request unless --keepalive is given (then it keeps one connection). --paths N spreads requests over
URL/1 .. URL/N. Prints requests per backend (the response body names the backend), errors, and latency
percentiles.
"""
import http.client
import sys
import threading
import time
from collections import Counter
from urllib.parse import urlparse

url, total, conc = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
args = sys.argv[4:]
keepalive = "--keepalive" in args
method = args[args.index("--method") + 1] if "--method" in args else "GET"
npaths = int(args[args.index("--paths") + 1]) if "--paths" in args else 0
u = urlparse(url)
counts, errors, lat = Counter(), Counter(), []
lock = threading.Lock()
next_i = iter(range(total))


def worker():
    conn = None
    while True:
        with lock:
            i = next(next_i, None)
        if i is None:
            break
        path = f"{u.path.rstrip('/')}/{i % npaths + 1}" if npaths else (u.path or "/")
        t0 = time.monotonic()
        try:
            if conn is None or not keepalive:
                conn = http.client.HTTPConnection(u.hostname, u.port or 80, timeout=10)
            conn.request(method, path, body=b"x" if method == "POST" else None)
            r = conn.getresponse()
            body = r.read().decode().strip()
            key = body if r.status == 200 else f"HTTP {r.status}"
            with lock:
                (counts if r.status == 200 else errors)[key] += 1
                lat.append(time.monotonic() - t0)
            if not keepalive:
                conn.close()
        except Exception as e:  # noqa: BLE001
            with lock:
                errors[type(e).__name__] += 1
            conn = None


threads = [threading.Thread(target=worker) for _ in range(conc)]
t0 = time.monotonic()
for t in threads:
    t.start()
for t in threads:
    t.join()
elapsed = time.monotonic() - t0
lat.sort()


def pct(p):
    return lat[min(len(lat) - 1, int(p * len(lat)))] if lat else float("nan")


per = " ".join(f"{k}={v}" for k, v in sorted(counts.items()))
err = " ".join(f"{k}={v}" for k, v in sorted(errors.items())) or "none"
print(f"  per backend: {per}  errors: {err}  p50={pct(0.5):.3f}s p95={pct(0.95):.3f}s "
      f"p99={pct(0.99):.3f}s  total {elapsed:.2f}s")
