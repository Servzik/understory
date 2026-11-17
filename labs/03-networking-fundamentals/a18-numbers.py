"""A18 lab: capacity maths, queueing, percentiles. Runs inside the lab container (see run-a18.sh).

Sections 1 to 6 are discrete-event simulations with fixed random seeds (fast and repeatable; the
chapter labels their output "simulated"). Section 7 runs a real single-worker HTTP server under
open-loop Poisson load and compares it with a simulation fed the same arrival times.
"""
import heapq
import http.client
import random
import statistics
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer

passed = failed = 0


def ok(msg):
    global passed
    passed += 1
    print(f"  PASS: {msg}")


def bad(msg):
    global failed
    failed += 1
    print(f"  FAIL: {msg}")


def section(t):
    print(f"\n========== {t} ==========")


def pct(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(p * len(xs)))]


def mm1(lam, mean_service, n, rng, servers=1):
    """Simulate a FIFO queue with Poisson arrivals and exponential service; return latencies."""
    t = 0.0
    free_at = [0.0] * servers  # time each server becomes free (min-heap)
    heapq.heapify(free_at)
    lat = []
    for _ in range(n):
        t += rng.expovariate(lam)
        start = max(t, heapq.heappop(free_at))
        done = start + rng.expovariate(1 / mean_service)
        heapq.heappush(free_at, done)
        lat.append(done - t)
    return lat


section("1. Utilisation and latency: one server, 10 ms average service (simulated, 200,000 requests each)")
rng = random.Random(42)
S = 0.010
print(f"  {'load':>5} {'mean ms':>8} {'theory':>7} {'p50 ms':>7} {'p99 ms':>7}")
res = {}
for rho in (0.5, 0.7, 0.8, 0.9, 0.95):
    lat = mm1(rho / S, S, 200_000, rng)
    mean = statistics.fmean(lat)
    res[rho] = (mean, pct(lat, 0.99))
    print(f"  {rho:5.2f} {mean*1000:8.1f} {S/(1-rho)*1000:7.1f} {pct(lat,0.5)*1000:7.1f} {pct(lat,0.99)*1000:7.1f}")
if abs(res[0.9][0] - S / 0.1) / (S / 0.1) < 0.1 and res[0.95][1] > 4 * res[0.7][1]:
    ok("mean latency follows S/(1-load); going from 70% to 95% load multiplied p99 by "
       f"{res[0.95][1]/res[0.7][1]:.1f}")
else:
    bad("queueing curve not as expected")

section("2. Many servers share the load better: 90% load on 1 server vs on 8 servers (simulated)")
one = mm1(0.9 / S, S, 200_000, random.Random(1), servers=1)
eight = mm1(8 * 0.9 / S, S, 200_000, random.Random(1), servers=8)
for name, lat in (("1 server ", one), ("8 servers", eight)):
    print(f"  {name}: mean {statistics.fmean(lat)*1000:6.1f} ms  p99 {pct(lat,0.99)*1000:6.1f} ms")
if pct(eight, 0.99) < pct(one, 0.99) / 3:
    ok("at the same 90% utilisation, a pooled set of 8 servers queued far less than one server")
else:
    bad("pooling effect not as expected")

section("3. Little's law: requests in the system = arrival rate x time in the system (simulated)")
rng = random.Random(7)
lam, n = 80.0, 100_000
t, events, free_at, lat = 0.0, [], 0.0, []
for _ in range(n):
    t += rng.expovariate(lam)
    start = max(t, free_at)
    free_at = start + rng.expovariate(1 / S)
    events.append((t, +1)); events.append((free_at, -1)); lat.append(free_at - t)
events.sort()
area, cur, last = 0.0, 0, events[0][0]
for when, d in events:
    area += cur * (when - last); cur += d; last = when
L = area / (events[-1][0] - events[0][0])
W = statistics.fmean(lat)
print(f"  arrival rate {lam:.0f}/s, mean time in system {W*1000:.1f} ms -> lambda x W = {lam*W:.2f}")
print(f"  time-averaged number of requests in the system, counted directly: {L:.2f}")
if abs(L - lam * W) / L < 0.03:
    ok("L = lambda x W held to within 3%: it needs no assumption about the arrival or service pattern")
else:
    bad("Little's law check failed")

section("4. Percentiles do not average: 10 hosts, one of them slow (simulated)")
rng = random.Random(3)
hosts = []
for h in range(10):
    base = 0.050 if h == 0 else 0.010
    hosts.append([rng.expovariate(1 / base) for _ in range(10_000)])
p99s = [pct(x, 0.99) for x in hosts]
merged = [v for x in hosts for v in x]
avg_p99, true_p99 = statistics.fmean(p99s), pct(merged, 0.99)
print(f"  per-host p99 (ms): {' '.join(f'{p*1000:.0f}' for p in p99s)}")
print(f"  average of the per-host p99s: {avg_p99*1000:.0f} ms   p99 of all requests together: {true_p99*1000:.0f} ms")
print(f"  share of all requests slower than 100 ms: {sum(v > 0.1 for v in merged)/len(merged)*100:.2f}%")
if abs(avg_p99 - true_p99) / true_p99 > 0.2:
    ok("averaging percentiles gave a wrong answer; merge histograms (or raw data), then take the percentile")
else:
    bad("expected the averaged p99 to differ from the true p99")

section("5. Fan-out: a request waits for N backends, each slow (100 ms) 1% of the time (simulated)")
rng = random.Random(5)
rows = []
for N in (1, 10, 50, 100):
    trials = 20_000
    slow = sum(any(rng.random() < 0.01 for _ in range(N)) for _ in range(trials)) / trials
    rows.append((N, slow, 1 - 0.99 ** N))
    print(f"  N={N:3d}: requests that hit at least one slow backend: {slow*100:5.1f}%   (1 - 0.99^N = {(1-0.99**N)*100:5.1f}%)")
if abs(rows[3][1] - rows[3][2]) < 0.02 and rows[3][1] > 0.6:
    ok("with 100 backends, a 1-in-100 slow backend made about 63% of user requests slow")
else:
    bad("fan-out result not as expected")

section("6. Coordinated omission: the server stalls for 1 s once; two load generators measure it (simulated)")
# The server answers in 2 ms, except that it stalls completely from t=5.0 s to t=6.0 s.
# Closed loop: one client sends the next request only after the previous answer (like a naive tool).
# Open loop: requests are scheduled every 10 ms regardless, and latency is measured from the schedule.
def service_done(start):
    if 5.0 <= start < 6.0:
        return 6.0 + 0.002
    return start + 0.002


closed, t = [], 0.0
while t < 10.0:
    done = service_done(t); closed.append(done - t); t = done + 0.008  # 10 ms pacing between requests
opened, busy_until = [], 0.0
for i in range(1000):
    sched = i * 0.010
    start = max(sched, busy_until)
    done = service_done(start); busy_until = done; opened.append(done - sched)
for name, lat in (("closed loop (waits for each answer)", closed), ("open loop (fixed schedule)", opened)):
    print(f"  {name:38s} requests {len(lat):4d}  p50 {pct(lat,0.5)*1000:6.1f} ms  p99 {pct(lat,0.99)*1000:7.1f} ms  max {max(lat)*1000:7.1f} ms")
if pct(closed, 0.99) < 0.01 and pct(opened, 0.99) > 0.5:
    ok("the closed-loop tool recorded one slow request and a tiny p99; the open-loop schedule showed the real p99")
else:
    bad("coordinated-omission result not as expected")

section("7. Reality check: a real single-worker HTTP server (own process), 5 ms of work per request, open-loop Poisson load")
import subprocess
import sys
import json

SERVER = r"""
import json, time
from http.server import BaseHTTPRequestHandler, HTTPServer
busy = [0.0, 0]
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    def log_message(self, *a): pass
    def do_GET(self):
        t0 = time.perf_counter()
        if self.path == "/stats":
            body = json.dumps({"busy": busy[0], "n": busy[1]}).encode()
        else:
            end = t0 + 0.005
            while time.perf_counter() < end:   # 5 ms of CPU work, one request at a time
                pass
            body = b"ok"
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
        if self.path != "/stats":
            busy[0] += time.perf_counter() - t0; busy[1] += 1
class S(HTTPServer):
    request_queue_size = 1024
S(("127.0.0.1", 8099), H).serve_forever()
"""
proc = subprocess.Popen([sys.executable, "-c", SERVER])
time.sleep(1.0)
port = 8099


def get(path):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
    c.request("GET", path); body = c.getresponse().read(); c.close()
    return body


def arrivals(rate, n, seed):
    rng, when, out = random.Random(seed), 0.0, []
    for _ in range(n):
        when += rng.expovariate(rate); out.append(when)
    return out


def run(rate, n, seed):
    lat, lock, threads = [], threading.Lock(), []
    t0 = time.perf_counter() + 0.2

    def one(sched):
        delay = t0 + sched - time.perf_counter()
        if delay > 0:
            time.sleep(delay)
        get("/")
        with lock:
            lat.append(time.perf_counter() - (t0 + sched))  # measured from the scheduled send time

    for when in arrivals(rate, n, seed):
        th = threading.Thread(target=one, args=(when,)); th.start(); threads.append(th)
    for th in threads:
        th.join()
    return lat


def mdc(times, service):
    """Constant service time, one server, given arrival times (M/D/1 when the times are Poisson)."""
    free_at, lat = 0.0, []
    for t in times:
        start = max(t, free_at); free_at = start + service; lat.append(free_at - t)
    return lat


run(20, 200, 11)                                   # warm-up at light load
st = json.loads(get("/stats"))
svc = st["busy"] / st["n"]
print(f"  server-side busy time per request (measured in the server): {svc*1000:.2f} ms")
real = {}
for rho in (0.5, 0.9):
    rate = rho / svc
    b0 = json.loads(get("/stats"))
    t_start = time.perf_counter()
    lat = run(rate, 2000, 12)
    b1 = json.loads(get("/stats"))
    util = (b1["busy"] - b0["busy"]) / (time.perf_counter() - t_start)
    real[rho] = lat
    sim = mdc(arrivals(rate, 2000, 12), svc)
    others = [pct(mdc(arrivals(rate, 2000, sd), svc), 0.99) for sd in range(13, 23)]
    print(f"  target {rho:.0%} ({rate:4.0f}/s), measured busy {util:.0%}: real p50 {pct(lat,0.5)*1000:5.1f} ms"
          f" p99 {pct(lat,0.99)*1000:6.1f} ms  | simulated, same arrivals: p50 {pct(sim,0.5)*1000:5.1f} p99 {pct(sim,0.99)*1000:6.1f}")
    print(f"      simulated p99 for 10 other random arrival sequences of 2,000 requests: "
          f"{min(others)*1000:.0f} to {max(others)*1000:.0f} ms")
proc.terminate()
ratio = pct(real[0.9], 0.99) / pct(real[0.5], 0.99)
r50 = pct(real[0.9], 0.5) / pct(real[0.5], 0.5)
if ratio > 1.8 and r50 > 2:
    ok(f"on a real server, 50% -> 90% target load multiplied p50 by {r50:.1f} and p99 by {ratio:.1f}")
else:
    bad(f"expected latency to grow sharply between 50% and 90% load (p50 x{r50:.1f}, p99 x{ratio:.1f})")

section("Result")
print(f"passed: {passed}  failed: {failed}")
raise SystemExit(0 if failed == 0 else 1)
