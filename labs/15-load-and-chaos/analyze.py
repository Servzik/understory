"""Analysis for the G12 lab (standard library only).

  analyze.py co RAW_JSON ARRIVALS_JSON STALL_START_MS STALL_MS
      k6 raw output (--out json) of one run and the service's arrival times: request count, latency percentiles
      from every sample, samples above 100 ms, arrivals at the service during the stall and in the same length of
      time before it
  analyze.py summary SUMMARY_JSON
      from k6's end-of-test summary: requests, achieved rate, http_req_duration avg/med/p95/p99/p99.9/max,
      dropped iterations, maximum VUs, failed-request rate, test duration (s)
  analyze.py mmc LAMBDA MEAN_MS C
      M/M/c (Poisson arrivals, exponential service, c servers): utilisation, probability of waiting (Erlang C),
      mean and 99th-percentile response time
  analyze.py sim LAMBDA MEAN_MS C DIST [SECONDS] [SEEDS]
      simulation of evenly spaced arrivals, as k6's constant-arrival-rate sends them, to c servers with exponential
      (DIST=exp, the D/M/c queue) or constant (DIST=const) service times; by default 600 s of arrivals, 3 seeds;
      prints utilisation, mean, p50 and p99 response time (ms)
  analyze.py forecast USABLE INSTANCES SPARE
      a synthetic fleet demand series (fixed seed; 26 weeks of daily peaks growing 3% a week, quieter weekends,
      noise), a log-linear fit on weekly peaks, and the week the fitted peak, and its upper 95% prediction bound,
      reach the fleet's planning limit USABLE x (INSTANCES - SPARE) (computed, not measured)
  analyze.py window SERIES_JSON T1 T2
      from the G14 gateway's per-second counters (/series), rates per second between T1 and T2 (seconds since the
      gateway's reset): offered user requests, goodput (successful), backend attempts, attempts per request, retries,
      breaker rejections, budget denials
  analyze.py recovery SERIES_JSON START END
      seconds from START until goodput is at least 90% of offered for three seconds in a row ("none" before END)
  analyze.py collapsed SERIES_JSON T1 T2
      seconds between T1 and T2 with goodput below 10% of offered, and the length of the window
  analyze.py okq SUMMARY_JSON
      median and p99 of successful requests only (k6's http_req_duration{expected_response:true})
  analyze.py timeline SERIES_JSON END [STEP]
      offered/goodput/attempts per second in STEP-second windows (default 5) up to END
"""
import heapq, json, math, random, sys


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


def sim(lam, mean_ms, c, dist, seconds, seeds):
    """Evenly spaced arrivals, c servers, first come first served; returns rho, mean, p50, p99 (ms)."""
    rts = []
    n = int(lam * seconds)
    for seed in range(seeds):
        rnd = random.Random(seed)
        free = [0.0] * c                       # min-heap of the times each server becomes free
        for i in range(n):
            t = i / lam
            start = max(t, heapq.heappop(free))
            s = (rnd.expovariate(1000.0 / mean_ms) if dist == "exp" else mean_ms / 1000.0)
            heapq.heappush(free, start + s)
            if i >= n // 10:                   # discard the first tenth (warm-up)
                rts.append((start + s - t) * 1000)
    return lam * mean_ms / 1000.0 / c, sum(rts) / len(rts), pct(rts, .5), pct(rts, .99)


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
        j = json.load(open(a[0])); d = j["metrics"]
        t = d["http_req_duration"]["values"]
        reqs = d["http_reqs"]["values"]
        drop = d.get("dropped_iterations", {}).get("values", {}).get("count", 0)
        vm = d.get("vus_max", {}).get("values", {})
        failed = d.get("http_req_failed", {}).get("values", {}).get("rate", 0)
        dur = j.get("state", {}).get("testRunDurationMs", 0) / 1000
        print("requests %d rate %.1f avg %.2f med %.2f p95 %.2f p99 %.2f p99.9 %.2f max %.1f dropped %d vus_max %d failed %.4f duration %.2f" % (
            reqs["count"], reqs["rate"], t["avg"], t["med"], t["p(95)"], t["p(99)"], t["p(99.9)"], t["max"], drop,
            vm.get("max", vm.get("value", 0)), failed, dur))
    elif cmd == "mmc":
        rho, pw, mean, p99 = mmc(float(a[0]), float(a[1]), int(a[2]))
        print("rho %.3f pwait %.3f mean %.2f p99 %.2f" % (rho, pw, mean, p99))
    elif cmd == "sim":
        lam, mean_ms, c, dist = float(a[0]), float(a[1]), int(a[2]), a[3]
        seconds = float(a[4]) if len(a) > 4 else 600; seeds = int(a[5]) if len(a) > 5 else 3
        rho, mean, p50, p99 = sim(lam, mean_ms, c, dist, seconds, seeds)
        if rho >= 1:
            print("rho %.3f mean unstable p50 unstable p99 unstable" % rho)
        else:
            print("rho %.3f mean %.2f p50 %.2f p99 %.2f" % (rho, mean, p50, p99))
    elif cmd == "forecast":
        usable, inst, spare = float(a[0]), int(a[1]), int(a[2])
        rnd = random.Random(12)
        daily = []
        for d in range(26 * 7):
            weekly = 0.75 if d % 7 in (5, 6) else 1.0
            daily.append(220 * (1.03 ** (d / 7)) * weekly * (1 + rnd.gauss(0, 0.04)))
        weeks = [max(daily[w * 7:(w + 1) * 7]) for w in range(26)]
        xs = list(range(26)); ys = [math.log(v) for v in weeks]
        mx, my = sum(xs) / 26, sum(ys) / 26
        sxx = sum((x - mx) ** 2 for x in xs)
        b = sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / sxx
        a0 = my - b * mx
        resid = [y - (a0 + b * x) for x, y in zip(xs, ys)]
        sd = math.sqrt(sum(r * r for r in resid) / (26 - 2))
        limit = usable * (inst - spare)
        cross = (math.log(limit) - a0) / b
        upper = None
        for w10 in range(250, 3000):           # first week (0.1 steps) where the upper 95% prediction bound crosses
            w = w10 / 10
            se = sd * math.sqrt(1 + 1 / 26 + (w - mx) ** 2 / sxx)
            if a0 + b * w + 1.645 * se >= math.log(limit):
                upper = w; break
        print("weeks 26 last_week_peak %.0f fitted_growth_per_week %.2f%% true_growth 3.00%% limit %.0f fitted_crosses_in %.1f upper_bound_crosses_in %.1f" % (
            weeks[-1], (math.exp(b) - 1) * 100, limit, cross - 25, (upper - 25) if upper else float("nan")))
    elif cmd == "window":
        s = json.load(open(a[0])); t1, t2 = int(a[1]), int(a[2])
        tot = [0] * 6
        for k, v in s.items():
            if t1 <= int(k) < t2:
                tot = [x + y for x, y in zip(tot, v)]
        n = max(1, t2 - t1); req = max(1, tot[0])
        print("seconds %d offered %.1f goodput %.1f attempts %.1f per_request %.2f retries %.1f breaker_rejects %.1f budget_denied %.1f" % (
            n, tot[0] / n, tot[1] / n, tot[2] / n, tot[2] / req, tot[3] / n, tot[4] / n, tot[5] / n))
    elif cmd == "recovery":
        s = json.load(open(a[0])); start, end = int(a[1]), int(a[2])
        def ok(t):
            v = s.get(str(t), [0] * 6)
            return v[0] > 0 and v[1] >= 0.9 * v[0]
        rec = next((t for t in range(start, end - 2) if ok(t) and ok(t + 1) and ok(t + 2)), None)
        print("none" if rec is None else rec - start)
    elif cmd == "collapsed":
        s = json.load(open(a[0])); t1, t2 = int(a[1]), int(a[2])
        n = sum(1 for t in range(t1, t2) if s.get(str(t), [0] * 6)[0] and s[str(t)][1] < 0.1 * s[str(t)][0])
        print(n, t2 - t1)
    elif cmd == "okq":
        d = json.load(open(a[0]))["metrics"].get("http_req_duration{expected_response:true}", {}).get("values", {})
        print("%.2f %.2f" % (d.get("med", float("nan")), d.get("p(99)", float("nan"))))
    elif cmd == "timeline":
        s = json.load(open(a[0])); end = int(a[1]); step = int(a[2]) if len(a) > 2 else 5
        out = []
        for t in range(0, end, step):
            tot = [0] * 6
            for k, v in s.items():
                if t <= int(k) < t + step:
                    tot = [x + y for x, y in zip(tot, v)]
            out.append("%d-%ds %.0f/%.0f/%.0f" % (t, t + step, tot[0] / step, tot[1] / step, tot[2] / step))
        print("  ".join(out))
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main(*sys.argv[1:])
