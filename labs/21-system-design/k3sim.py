"""K3 lab: a seeded discrete-event simulation of a CI runner fleet over one working day (Python standard library only).
Everything it prints is SIMULATED or COMPUTED from stated assumptions; nothing is measured on a real CI system.

Model: jobs arrive as a Poisson process whose rate follows an hourly working-day profile (assumption below); each job
needs one runner for an exponentially distributed time (mean 8 minutes, assumption); jobs wait in one FIFO queue.
Policies:
  static N           N runners always up
  autoscale W D MAX  ephemeral runners, one job each, created on demand; the target number of runners is
                     W + the jobs assigned (queued or running), capped at MAX, which is the rule GitHub documents for
                     Actions Runner Controller's minRunners; a new runner is ready D minutes after it is requested.
                     W can apply only in working hours (a schedule; ARC itself has no schedule, its docs suggest cron)

  k3sim.py erlang C LOAD_ERLANGS MEAN_MIN T_MIN   Erlang C: P(wait), mean wait, P(wait > T) for C servers
  k3sim.py size LOAD_ERLANGS MEAN_MIN T_MIN P      smallest C with P(wait > T) <= P
  k3sim.py validate                                M/M/c simulation against Erlang C
  k3sim.py day POLICY ARGS...                      one simulated day (seeded) with the profile below
"""
import heapq, json, math, random, sys

MEAN = 8.0                                     # minutes per job (assumption)
JOBS_PER_DAY = 12000                           # 1,000 engineers x 4 pipelines x 3 jobs (assumption)
WEIGHTS = [0.02] * 7 + [0.3, 0.7, 1, 1, 1, 0.6, 1, 1, 1, 1, 0.6, 0.3] + [0.05] * 5   # hours 0-23 (assumption)
WORK = range(8, 18)                            # hours with a warm pool in the scheduled policy


def erlang_c(c, e):
    # Erlang B by the usual recursion (no large factorials), then Erlang C = c*B / (c - e*(1 - B))
    if e >= c:
        return 1.0
    b = 1.0
    for k in range(1, c + 1):
        b = e * b / (k + e * b)
    return c * b / (c - e * (1 - b))


def erlang(c, e, mean, t):
    pw = erlang_c(c, e)
    rate = c / mean - e / mean                 # c*mu - lambda, per minute
    return {"servers": c, "erlangs": e, "p_wait": pw, "mean_wait_min": pw / rate if rate > 0 else float("inf"),
            "p_wait_over_t": pw * math.exp(-rate * t) if rate > 0 else 1.0}


def size(e, mean, t, p):
    c = max(1, int(e) + 1)
    while erlang(c, e, mean, t)["p_wait_over_t"] > p:
        c += 1
    return c


def profile():
    tot = sum(WEIGHTS)
    return [JOBS_PER_DAY * w / tot / 60.0 for w in WEIGHTS]   # jobs a minute in each hour


def arrivals_day(rng):
    rates = profile(); peak = max(rates); t = 0.0; out = []
    while True:                                # thinning of a Poisson process at the peak rate
        t += rng.expovariate(peak)
        if t >= 1440:
            return out
        if rng.random() < rates[int(t // 60)] / peak:
            out.append(t)


def pct(xs, q):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(q * len(xs)))] if xs else 0.0


def summary(waits, runner_minutes, services):
    return {"jobs": len(waits), "wait_p50_min": round(pct(waits, 0.5), 2), "wait_p95_min": round(pct(waits, 0.95), 2),
            "wait_p99_min": round(pct(waits, 0.99), 2), "wait_mean_min": round(sum(waits) / len(waits), 2),
            "waited_share": round(sum(1 for w in waits if w > 1e-9) / len(waits), 3),
            "runner_hours": round(runner_minutes / 60, 1), "job_hours": round(sum(services) / 60, 1),
            "busy_share": round(sum(services) / runner_minutes, 3)}


def run_static(arr, svc, n):
    free = [0.0] * n; heapq.heapify(free); waits = []
    for a, s in zip(arr, svc):                 # FIFO with n servers: each job takes the earliest-free server
        f = heapq.heappop(free); start = max(a, f); waits.append(start - a); heapq.heappush(free, start + s)
    end = max(1440.0, max(free))
    return waits, n * end


def run_autoscale(arr, svc, warm, delay, cap, schedule):
    # events: (time, order, kind, data); kinds: arrive, ready, done
    ev = []; seq = 0
    for i, a in enumerate(arr):
        heapq.heappush(ev, (a, seq, "arrive", i)); seq += 1
    queue = []; idle = []; starting = 0; running = 0; runner_min = 0.0; waits = [None] * len(arr)
    created = {}                                # runner id -> creation time
    rid = 0

    def w_at(t):
        return warm if (not schedule or int(t // 60) % 24 in WORK) else 0

    def reconcile(t):
        nonlocal starting, rid, seq, runner_min
        target = min(cap, w_at(t) + len(queue) + running)
        current = len(idle) + starting + running
        while current < target:
            created[rid] = t; heapq.heappush(ev, (t + delay, seq, "ready", rid)); seq += 1
            rid += 1; starting += 1; current += 1
        while current > target and idle:       # scale down idle runners only
            r = idle.pop(); runner_min += t - created.pop(r); current -= 1

    # a warm pool already exists at the start of the day if the schedule says so
    for _ in range(w_at(0.0)):
        created[rid] = 0.0; idle.append(rid); rid += 1
    while ev:
        t, _, kind, x = heapq.heappop(ev)
        if kind == "arrive":
            if idle:
                r = idle.pop(); waits[x] = 0.0; running += 1
                heapq.heappush(ev, (t + svc[x], seq, "done", r)); seq += 1
            else:
                queue.append(x)
        elif kind == "ready":
            starting -= 1
            if queue:
                j = queue.pop(0); waits[j] = t - arr[j]; running += 1
                heapq.heappush(ev, (t + svc[j], seq, "done", x)); seq += 1
            else:
                idle.append(x)
        else:                                   # done: an ephemeral runner is deleted after its job
            running -= 1; runner_min += t - created.pop(x)
        reconcile(t)
        if not ev and idle:                     # day over: count idle runners until midnight
            for r in idle:
                runner_min += max(1440.0, t) - created.pop(r)
            idle.clear()
    return waits, runner_min


DAYS = 20                                      # simulated days (seeds 1..20); one day is one sample, not a result


def cmd_day(policy, *args):
    days = []; split = [0, 0, 0, 0]               # jobs and waiters in working hours, then outside them
    for seed in range(1, DAYS + 1):
        rng = random.Random(seed)
        arr = arrivals_day(rng); svc = [rng.expovariate(1 / MEAN) for _ in arr]
        if policy == "static":
            waits, rm = run_static(arr, svc, int(args[0]))
        else:
            warm, delay, cap = int(args[0]), float(args[1]), int(args[2])
            sched = len(args) > 3 and args[3] == "scheduled"
            waits, rm = run_autoscale(arr, svc, warm, delay, cap, sched)
        days.append(summary(waits, rm, svc))
        for a, w in zip(arr, waits):
            i = 0 if int(a // 60) in WORK else 2
            split[i] += 1; split[i + 1] += w > 1e-9
    med = lambda k: round(pct([d[k] for d in days], 0.5), 2)
    out = {"policy": policy, "args": list(args), "days": DAYS,
           "wait_p50_min": med("wait_p50_min"), "wait_p95_min_median_day": med("wait_p95_min"),
           "wait_p95_min_worst_day": max(d["wait_p95_min"] for d in days),
           "wait_p99_min_worst_day": max(d["wait_p99_min"] for d in days),
           "waited_share": med("waited_share"), "waited_share_working_hours": round(split[1] / split[0], 3),
           "waited_share_outside": round(split[3] / split[2], 3),
           "runner_hours": med("runner_hours"), "job_hours": med("job_hours"),
           "busy_share": med("busy_share"), "peak_jobs_per_min": round(max(profile()), 2),
           "peak_erlangs": round(max(profile()) * MEAN, 1), "average_erlangs": round(JOBS_PER_DAY * MEAN / 1440, 1)}
    print(json.dumps(out))


def cmd_validate():
    rng = random.Random(7); c, lam = 10, 1.0; mu = 1 / MEAN     # 8 erlangs on 10 servers (80% busy)
    t = 0.0; arr = []; svc = []
    for _ in range(300000):
        t += rng.expovariate(lam); arr.append(t); svc.append(rng.expovariate(mu))
    waits, _ = run_static(arr, svc, c)
    waits = waits[20000:]                       # drop the warm-up
    sim = {"p_wait": sum(1 for w in waits if w > 1e-9) / len(waits), "mean_wait_min": sum(waits) / len(waits)}
    print(json.dumps({"simulated": sim, "erlang_c": erlang(c, lam * MEAN, MEAN, 1.0)}))


if __name__ == "__main__":
    c, a = sys.argv[1], sys.argv[2:]
    if c == "erlang":
        print(json.dumps(erlang(int(a[0]), float(a[1]), float(a[2]), float(a[3]))))
    elif c == "size":
        print(json.dumps({"servers": size(float(a[0]), float(a[1]), float(a[2]), float(a[3]))}))
    elif c == "validate":
        cmd_validate()
    else:
        cmd_day(*a)
