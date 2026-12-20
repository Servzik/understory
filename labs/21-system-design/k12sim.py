"""K12: many small fine-tuning loops on one pool of GPUs. Simulation in virtual time, seeded; all sizes are assumptions.

A pool works in cycles of CYCLE_S seconds. Each cycle has room for CAPACITY units of work (think: tokens) and can mix
work for many LoRA adapters that share one frozen base model. A tenant's loop submits one batch, waits for the result,
thinks (prepares the next batch on its own machine) and submits again; a "pipelined" tenant keeps two batches submitted.

  python k12sim.py            prints one JSON object
"""
import collections
import json
import random

CYCLE_S, CAPACITY = 4.0, 100
HOURS = 2.0


def run(tenants, policy="fifo", heavy=None, pipelined=False, think_s=3.0, seed=1):
    """tenants: number of ordinary loops, batches of 5 to 20 units. heavy: units of work a greedy tenant keeps queued.
    policy "fifo" serves in arrival order; "fair" takes one batch per tenant in turn."""
    rng, now, end = random.Random(seed), 0.0, HOURS * 3600
    waiting = []                                     # (submit time, tenant, units)
    arrivals = []                                    # future submissions, as (time, tenant, units)
    size = {t: rng.randint(5, 20) for t in range(tenants)}
    for t in range(tenants):
        for k in range(2 if pipelined else 1):
            arrivals.append((rng.uniform(0, 8), t, size[t]))
    used, cycles, waits, steps, order = 0, 0, collections.defaultdict(list), collections.Counter(), collections.deque()
    while now < end:
        waiting += [a for a in arrivals if a[0] <= now]
        arrivals = [a for a in arrivals if a[0] > now]
        if heavy:
            queued = sum(u for _, t, u in waiting if t == "heavy")
            while queued < heavy:
                waiting.append((now, "heavy", 20))
                queued += 20
        if policy == "fifo":
            waiting.sort(key=lambda a: a[0])
            queue = waiting
        else:                                        # round robin: the first batch of every tenant, then the second ...
            by = collections.defaultdict(list)
            for a in sorted(waiting, key=lambda a: a[0]):
                by[a[1]].append(a)
            names = sorted(by, key=lambda t: by[t][0][0])
            queue = [by[t][i] for i in range(max(map(len, by.values()), default=0)) for t in names if i < len(by[t])]
        room, taken = CAPACITY, []
        for a in queue:
            if a[2] <= room:
                taken.append(a)
                room -= a[2]
            elif policy == "fifo":
                break                                # strict order: the head blocks the rest
        for a in taken:
            waiting.remove(a)
            done = now + CYCLE_S
            waits[a[1]].append(done - a[0])
            steps[a[1]] += 1
            if a[1] != "heavy":
                # A pipelined client prepares the next batch while the previous one runs, so it submits at once.
                arrivals.append((done + (0 if pipelined else rng.expovariate(1 / think_s)), a[1], a[2]))
        used, cycles, now = used + CAPACITY - room, cycles + 1, now + CYCLE_S
    normal = sorted(w for t, ws in waits.items() if t != "heavy" for w in ws)
    n_steps = sum(c for t, c in steps.items() if t != "heavy")
    return {"tenants": tenants, "utilisation": round(used / (cycles * CAPACITY), 3),
            "steps_per_tenant_hour": round(n_steps / tenants / HOURS), "wait_p50_s": round(normal[len(normal) // 2], 1),
            "wait_p95_s": round(normal[int(.95 * len(normal))], 1), "heavy_share_of_work": round(20 * steps["heavy"] / max(1, used), 2)}


out = {"cycle_s": CYCLE_S, "capacity_units": CAPACITY,
       "one_tenant_per_pool": run(1), "shared_8": run(8), "shared_8_pipelined": run(8, pipelined=True),
       "shared_16": run(16), "shared_16_pipelined": run(16, pipelined=True), "shared_32": run(32),
       "greedy_fifo": run(8, heavy=2000), "greedy_fair": run(8, "fair", heavy=2000)}
print(json.dumps(out))
