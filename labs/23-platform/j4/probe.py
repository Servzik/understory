# Tenant "latency": time a fixed unit of CPU work again and again for 12 seconds, drop the first 2 seconds
# (a short-lived burst was barely slowed in early runs), and print the median, p95 and max in ms.
import statistics, time
start, runs = time.perf_counter(), []
while time.perf_counter() - start < 12:
    t = time.perf_counter()
    sum(range(3_000_000))
    if t - start >= 2:
        runs.append((time.perf_counter() - t) * 1000)
runs.sort()
print(f"median {statistics.median(runs):.0f} ms, p95 {runs[int(len(runs) * 0.95) - 1]:.0f} ms, max {runs[-1]:.0f} ms, n {len(runs)}")
