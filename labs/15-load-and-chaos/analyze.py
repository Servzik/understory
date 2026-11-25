"""Analysis for the G12 lab (standard library only).

  analyze.py co RAW_JSON ARRIVALS_JSON STALL_START_MS STALL_MS
      k6 raw output (--out json) of one run and the service's arrival times: request count, latency percentiles
      from every sample, samples above 100 ms, arrivals at the service during the stall and in the same length of
      time before it
  analyze.py summary SUMMARY_JSON
      from k6's end-of-test summary: requests, achieved rate, http_req_duration avg/med/p95/p99/p99.9/max,
      dropped iterations, maximum VUs
  analyze.py mmc LAMBDA MEAN_MS C
      M/M/c prediction: utilisation, probability of waiting (Erlang C), mean and 99th-percentile response time
  analyze.py forecast CAPACITY TARGET_UTIL
      a synthetic demand series (fixed seed; 26 weeks of daily peaks, growth and a weekly pattern), a log-linear fit
      on weekly peaks, and the week the fitted peak crosses CAPACITY x TARGET_UTIL (computed, not measured)
"""
import json, math, random, sys


def pct(xs, q):
    xs = sorted(xs)
    if not xs:
        return float("nan")
    k = (len(xs) - 1) * q
    f = math.floor(k); c = min(f + 1, len(xs) - 1)
    return xs[f] + (xs[c] - xs[f]) * (k - f)


def erlang_c(c, a):
    """Probability that an arrival waits, for c servers and offered load a = lambda / mu (a < c)."""
    s = sum(a ** k / math.factorial(k) for k in range(c))
    top = a ** c / math.factorial(c) * c / (c - a)
    return top / (s + top)


def mmc(lam, mean_ms, c):
    mu = 1000.0 / mean_ms
    a = lam / mu; rho = a / c
    if rho >= 1:
        return rho, 1.0, float("inf"), float("inf")
    pw = erlang_c(c, a)
    mean = (pw / (c * mu - lam) + 1 / mu) * 1000
    ra, rb = c * mu - lam, mu          # response = (wait: 0 w.p. 1-pw, else Exp(ra)) + Exp(rb)

    def tail(t):
        if abs(ra - rb) < 1e-9:
            hyp = math.exp(-rb * t) * (1 + rb * t)
        else:
            hyp = (ra * math.exp(-rb * t) - rb * math.exp(-ra * t)) / (ra - rb)
        return (1 - pw) * math.exp(-rb * t) + pw * hyp
    lo, hi = 0.0, 60.0
    for _ in range(200):
        mid = (lo + hi) / 2
        lo, hi = (mid, hi) if tail(mid) > 0.01 else (lo, mid)
    return rho, pw, mean, hi * 1000


def main(cmd, *a):
    if cmd == "co":
        raw, arr, s0, sl = a[0], a[1], float(a[2]), float(a[3])
        lat = []
        for line in open(raw, encoding="utf-8"):
            if '"http_req_duration"' in line and '"Point"' in line:
                lat.append(json.loads(line)["data"]["value"])
        ar = json.load(open(arr))
        during = sum(1 for t in ar if s0 <= t < s0 + sl)
        before = sum(1 for t in ar if s0 - sl <= t < s0)
        print("requests %d p50 %.1f p99 %.1f p99.9 %.1f max %.1f slow100 %d arrivals_during %d arrivals_before %d" % (
            len(lat), pct(lat, .5), pct(lat, .99), pct(lat, .999), max(lat), sum(1 for x in lat if x > 100), during, before))
    elif cmd == "summary":
        d = json.load(open(a[0]))["metrics"]
        t = d["http_req_duration"]["values"]
        reqs = d["http_reqs"]["values"]
        drop = d.get("dropped_iterations", {}).get("values", {}).get("count", 0)
        vus = d.get("vus_max", {}).get("values", {}).get("max", d.get("vus_max", {}).get("values", {}).get("value", 0))
        print("requests %d rate %.1f avg %.2f med %.2f p95 %.2f p99 %.2f p99.9 %.2f max %.1f dropped %d vus_max %d" % (
            reqs["count"], reqs["rate"], t["avg"], t["med"], t["p(95)"], t["p(99)"], t["p(99.9)"], t["max"], drop, vus))
    elif cmd == "mmc":
        rho, pw, mean, p99 = mmc(float(a[0]), float(a[1]), int(a[2]))
        print("rho %.3f pwait %.3f mean %.2f p99 %.2f" % (rho, pw, mean, p99))
    elif cmd == "forecast":
        cap, target = float(a[0]), float(a[1])
        rnd = random.Random(12)
        daily = []
        for d in range(26 * 7):
            weekly = 0.75 if d % 7 in (5, 6) else 1.0
            daily.append(80 * (1.03 ** (d / 7)) * weekly * (1 + rnd.gauss(0, 0.04)))
        weeks = [max(daily[w * 7:(w + 1) * 7]) for w in range(26)]
        xs = list(range(26)); ys = [math.log(v) for v in weeks]
        mx, my = sum(xs) / 26, sum(ys) / 26
        b = sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / sum((x - mx) ** 2 for x in xs)
        a0 = my - b * mx
        limit = cap * target
        cross = (math.log(limit) - a0) / b
        print("weeks 26 last_week_peak %.0f fitted_growth_per_week %.2f%% true_growth 3.00%% limit %.0f crosses_week %.1f weeks_from_now %.1f" % (
            weeks[-1], (math.exp(b) - 1) * 100, limit, cross, cross - 25))
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main(*sys.argv[1:])
