"""K6 lab: a seeded discrete-event simulation of a shared GPU cluster (Python standard library only). Everything it
prints is SIMULATED or COMPUTED from stated assumptions; no GPU or real scheduler is involved.

Cluster: 16 nodes x 8 GPUs = 128 GPUs. Four teams, each with a nominal quota of 32 GPUs, in one cohort.
Jobs (assumptions): sizes 1, 2, 4, 8, 16, 32 GPUs with shares 40/20/15/15/7/3%; durations exponential, mean 2 h.
A job under 8 GPUs runs on one node; a job of 8 or more needs that many whole free nodes.
Demand: each team averages 24 GPUs busy but bursts for 6 hours a day (teams' bursts are 6 h apart).
Queue: best-effort FIFO (a job that does not fit is skipped, later ones may start), as in Kueue's BestEffortFIFO.
Policies:
  strict      a team never uses more than its 32
  borrow      a team may use any unused GPUs (cohort borrowing); nobody is preempted
  preempt     as borrow, and a team under its quota reclaims by preempting borrowed jobs (newest first);
              preempted jobs restart from their last checkpoint (every CKPT hours) and lose the rest
Placement: binpack (the fullest node that fits) or spread (the emptiest).

  k6sim.py deadlock          two 96-GPU gang jobs on 128 GPUs, pods placed one at a time, alternating
  k6sim.py run POLICY PLACEMENT [CKPT_HOURS]   7 days x 10 seeds
"""
import heapq, json, random, sys

NODES, PER = 16, 8
TEAMS, QUOTA = 4, 32
SIZES = [(1, .40), (2, .20), (4, .15), (8, .15), (16, .07), (32, .03)]
MEAN_H = 2.0
DAYS, SEEDS = 7, 10
HOURS = 30000                                    # validation horizon (3,000 h was 10-15% off: too short near saturation)
MEAN_GPUS = sum(g * p for g, p in SIZES)
AVG_JOBS_H = 24 / (MEAN_GPUS * MEAN_H)          # per team: 24 GPUs busy on average
BURST_H = 6
R_BURST = 2.3 * AVG_JOBS_H                       # rate in the team's burst window
R_LOW = (AVG_JOBS_H * 24 - R_BURST * BURST_H) / (24 - BURST_H)


def deadlock():
    # two gang jobs of 12 pods x 8 GPUs; a pod scheduler without gang admission places pods alternately
    free = NODES; placed = {"A": 0, "B": 0}; turn = "A"
    while free > 0:
        placed[turn] += 1; free -= 1; turn = "B" if turn == "A" else "A"
    pod_by_pod = {"A_pods": placed["A"], "B_pods": placed["B"], "needed": 12, "gpus_held_idle": (placed["A"] + placed["B"]) * PER,
                  "progress": "none: neither job has all 12 pods"}
    gang = {"A_pods": 12, "B_pods": 0, "gpus_running": 96, "gpus_free": 32, "B": "waits until A finishes"}
    print(json.dumps({"pod_by_pod": pod_by_pod, "all_or_nothing": gang}))


def jobs_for(rng):
    out = []
    for t in range(TEAMS):
        start = t * 6.0; h = 0.0
        while h < DAYS * 24:
            in_burst = ((h - start) % 24) < BURST_H
            h += rng.expovariate(R_BURST if in_burst else R_LOW)
            r = rng.random(); acc = 0
            for g, p in SIZES:
                acc += p
                if r <= acc:
                    break
            out.append({"team": t, "gpus": g, "arrive": h, "work": rng.expovariate(1 / MEAN_H)})
    out.sort(key=lambda j: j["arrive"])
    return [j for j in out if j["arrive"] < DAYS * 24]


def place(free, g, mode):
    if g >= PER:
        k = g // PER
        whole = [i for i, f in enumerate(free) if f == PER]
        return whole[:k] if len(whole) >= k else None
    fit = [i for i, f in enumerate(free) if f >= g]
    if not fit:
        return None
    return [min(fit, key=lambda i: (free[i], i)) if mode == "binpack" else max(fit, key=lambda i: (free[i], -i))]


def simulate(jobs, policy, mode, ckpt):
    free = [PER] * NODES; usage = [0] * TEAMS; queue = []; running = {}
    ev = []; seq = 0; waits = []; big_waits = []; lost = 0.0; busy = 0.0; preemptions = 0
    for i, j in enumerate(jobs):
        j.update({"id": i, "left": j["work"], "started": None}); heapq.heappush(ev, (j["arrive"], seq, "arrive", i)); seq += 1
    end = DAYS * 24

    def start(j, nodes, t):
        nonlocal seq
        g = j["gpus"]
        for n in nodes:
            free[n] -= g if g < PER else PER
        usage[j["team"]] += g; j["nodes"] = nodes; j["t0"] = t
        if j["started"] is None:
            j["started"] = t; waits.append(t - j["arrive"])
            if SIM_WAITS is not None:
                SIM_WAITS.append(t - j["arrive"])
            if g >= 16:
                big_waits.append(t - j["arrive"])
        j["gen"] = j.get("gen", 0) + 1
        running[j["id"]] = j; heapq.heappush(ev, (t + j["left"], seq, "done", (j["id"], j["gen"]))); seq += 1

    def stop(j, t):
        nonlocal busy
        g = j["gpus"]
        for n in j["nodes"]:
            free[n] += g if g < PER else PER
        usage[j["team"]] -= g; del running[j["id"]]
        busy += g * (min(t, end) - min(j["t0"], end))

    def allowed(j):
        if policy == "strict":
            return usage[j["team"]] + j["gpus"] <= QUOTA
        return True

    def try_preempt(j, t):
        nonlocal lost, preemptions
        if policy != "preempt" or usage[j["team"]] + j["gpus"] > QUOTA:
            return None
        victims = sorted([r for r in running.values() if usage[r["team"]] > QUOTA], key=lambda r: -r["t0"])
        chosen = []
        for v in victims:
            if usage[v["team"]] <= QUOTA:
                continue
            chosen.append(v); stop(v, t)
            nodes = place(free, j["gpus"], mode)
            if nodes:
                for c in chosen:
                    done = t - c["t0"]; saved = int(done / ckpt) * ckpt if ckpt > 0 else 0.0
                    lost += c["gpus"] * (done - saved); c["left"] -= saved; preemptions += 1
                    queue.insert(0, c)
                return nodes
        for c in chosen:                                   # could not make room: undo
            nodes_c = c["nodes"]
            for n in nodes_c:
                free[n] -= c["gpus"] if c["gpus"] < PER else PER
            usage[c["team"]] += c["gpus"]; running[c["id"]] = c
            busy_fix(c, t)
        return None

    def busy_fix(c, t):
        nonlocal busy
        busy -= c["gpus"] * (min(t, end) - min(c["t0"], end))

    def schedule(t):
        progress = True
        while progress:
            progress = False
            for j in list(queue):
                if not allowed(j):
                    continue
                nodes = place(free, j["gpus"], mode)
                if nodes is None:
                    nodes = try_preempt(j, t)
                if nodes:
                    queue.remove(j); start(j, nodes, t); progress = True
                    break

    while ev:
        t, _, kind, x = heapq.heappop(ev)
        if t > end and kind == "arrive":
            continue
        if kind == "arrive":
            queue.append(jobs[x])
        else:
            i, gen = x
            j = jobs[i]
            if i not in running or j["gen"] != gen:
                continue                                    # a stale event for a preempted run
            j["left"] = 0; stop(j, t)
        if t <= end:
            schedule(t)
    pct = lambda xs, q: sorted(xs)[min(len(xs) - 1, int(q * len(xs)))] if xs else None
    return {"utilisation": busy / (NODES * PER * end), "wait_p50_h": pct(waits, .5), "wait_p95_h": pct(waits, .95),
            "big_wait_p95_h": pct(big_waits, .95), "lost_gpu_hours": lost, "preemptions": preemptions,
            "unstarted_at_end": len(queue)}


def run(policy, mode, ckpt=0.5):
    rs = []
    for seed in range(1, SEEDS + 1):
        rs.append(simulate(jobs_for(random.Random(seed)), policy, mode, float(ckpt)))
    med = lambda k: round(sorted(r[k] for r in rs)[len(rs) // 2], 3)
    worst = lambda k: round(max(r[k] for r in rs), 2)
    print(json.dumps({"policy": policy, "placement": mode, "checkpoint_h": float(ckpt), "seeds": SEEDS, "days": DAYS,
                      "utilisation": med("utilisation"), "wait_p50_h": med("wait_p50_h"), "wait_p95_h": med("wait_p95_h"),
                      "wait_p95_h_worst": worst("wait_p95_h"), "big_wait_p95_h": med("big_wait_p95_h"),
                      "lost_gpu_hours_per_week": med("lost_gpu_hours"), "preemptions_per_week": med("preemptions"),
                      "offered_load": round(TEAMS * 24 / (NODES * PER), 3)}))


def validate():
    # one team, 1-GPU jobs, Poisson arrivals, strict quota of 32: an M/M/32 queue, compared with Erlang C (k3sim.py)
    import k3sim
    rng = random.Random(3); lam = 0.9 * QUOTA / MEAN_H; h = 0.0; jobs = []
    while h < HOURS:
        h += rng.expovariate(lam); jobs.append({"team": 0, "gpus": 1, "arrive": h, "work": rng.expovariate(1 / MEAN_H)})
    global DAYS
    keep = DAYS; DAYS = HOURS / 24.0
    free_waits = []
    r = simulate_waits(jobs)
    DAYS = keep
    ec = k3sim.erlang(QUOTA, lam * MEAN_H, MEAN_H, 0.0)
    print(json.dumps({"simulated": r, "erlang_c": {"p_wait": ec["p_wait"], "mean_wait_h": ec["mean_wait_min"]}}))


def simulate_waits(jobs):
    # the same scheduler, but returning every wait so the warm-up can be dropped
    global SIM_WAITS
    SIM_WAITS = []
    simulate(jobs, "strict", "binpack", 0.5)
    w = SIM_WAITS[2000:]
    return {"p_wait": sum(1 for x in w if x > 1e-9) / len(w), "mean_wait_h": sum(w) / len(w)}


SIM_WAITS = None

if __name__ == "__main__":
    if sys.argv[1] == "deadlock":
        deadlock()
    elif sys.argv[1] == "validate":
        validate()
    else:
        run(*sys.argv[2:])
