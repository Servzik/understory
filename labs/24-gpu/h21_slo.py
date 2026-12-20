"""H21 part 1: service levels of a training platform from its job history. Standard library only.

The history is SIMULATED (seeded): 30 days of jobs on 448 nodes of 8 GPUs. What is real is the arithmetic: the same
records give very different numbers depending on what you count. Each attempt of a job ends with a cause; the platform
owns "infra" and "preempted", the user owns "app" and "invalid", and nobody owns "cancelled".
"""
import collections
import heapq
import json
import random

rng = random.Random(21)
DAY, NODES, GPN = 24.0, 448, 8
NODE_MTBF_H = 2048 * 54 * 24 / 419                    # 6,335 h per node: from the Llama 3 paper, see k11sim.py
CKPT_H, DETECT_H, RESTORE_H = 0.5, 0.15, 0.1          # checkpoint every 30 min, 9 min to detect, 6 min to restore
CLASSES = {"fine-tune": (1, 1.0, 0.80), "medium": (4, 8.0, 0.15), "large": (16, 48.0, 0.05)}   # nodes, mean hours, share
jobs, t = [], 0.0
while t < 30 * DAY:
    t += rng.expovariate(8.0)                         # 8 submissions an hour
    r, kind = rng.random(), None
    for k, (n, h, share) in CLASSES.items():
        if r < share:
            kind = k
            break
        r -= share
    kind = kind or "fine-tune"
    n, h, _ = CLASSES[kind]
    x = rng.random()
    fate = "invalid" if x < 0.06 else "app" if x < 0.15 else "cancelled" if x < 0.22 else "ok"
    jobs.append({"id": len(jobs), "submit": t, "kind": kind, "nodes": n, "need": min(rng.expovariate(1 / h) + 0.05, 200),
                 "fate": fate, "cut": rng.random()})

free, q, running, now, done = NODES, [], [], 0.0, []
i = 0


def start(j, at):
    """Play a whole job forward: failures restart it from its last checkpoint."""
    clock, left, interrupts, recover, lost = at, j["need"], 0, [], 0.0
    if j["fate"] in ("app", "cancelled"):
        left *= j["cut"]
    while True:
        fail = rng.expovariate(j["nodes"] / NODE_MTBF_H)
        if fail >= left:
            clock += left
            break
        kept = int(fail / CKPT_H) * CKPT_H
        interrupts, left, lost = interrupts + 1, left - kept, lost + fail - kept
        rec = DETECT_H + RESTORE_H + rng.expovariate(1 / 0.05)
        recover.append(rec)
        clock += fail + rec
    end = {"ok": "succeeded", "app": "app", "cancelled": "cancelled"}[j["fate"]]
    # A few jobs meet a fault the platform does not recover from (a bad checkpoint, restarts used up).
    if end == "succeeded" and interrupts and rng.random() < 0.10:
        end = "infra"
    j.update(start=at, end=clock, result=end, interrupts=interrupts, recover=recover, lost=lost, productive=j["need"] if end == "succeeded" else 0.0)


while i < len(jobs) or q or running:
    while q and q[0]["nodes"] <= free:                # strict first come, first served: the head blocks the rest
        j = q.pop(0)
        free -= j["nodes"]
        start(j, now)
        heapq.heappush(running, (j["end"], j["id"], j["nodes"]))
    nxt = min(jobs[i]["submit"] if i < len(jobs) else 1e9, running[0][0] if running else 1e9)
    now = nxt
    if i < len(jobs) and jobs[i]["submit"] == nxt:
        j = jobs[i]
        i += 1
        if j["fate"] == "invalid":
            j.update(start=None, end=now, result="invalid", interrupts=0, recover=[], lost=0.0, productive=0.0)
        else:
            q.append(j)
    else:
        free += heapq.heappop(running)[2]

pct = lambda v, p: sorted(v)[min(len(v) - 1, int(p * len(v)))] if v else None
count = collections.Counter(j["result"] for j in jobs)
ran = [j for j in jobs if j["start"] is not None]
owned = count["succeeded"] + count["infra"]
alloc = sum((j["end"] - j["start"]) * j["nodes"] for j in ran)
rec = [x for j in ran for x in j["recover"]]
by = {}
for k in CLASSES:
    c = [j for j in ran if j["kind"] == k]
    ok = [j for j in c if j["result"] in ("succeeded", "infra")]
    by[k] = {"jobs": len(c), "interrupted_share": round(sum(j["interrupts"] > 0 for j in c) / len(c), 3),
             "platform_reliability": round(sum(j["result"] == "succeeded" for j in ok) / len(ok), 4),
             "queue_p50_min": round(60 * pct([j["start"] - j["submit"] for j in c], .5), 1),
             "queue_p95_min": round(60 * pct([j["start"] - j["submit"] for j in c], .95), 1)}
print(json.dumps({
    "jobs": len(jobs), "results": dict(count),
    "naive_success": round(count["succeeded"] / len(jobs), 4),
    "platform_reliability": round(count["succeeded"] / owned, 4),
    "interruptions": len(rec), "gpu_hours_per_interruption": round(alloc * GPN / len(rec)),
    "recover_p50_min": round(60 * pct(rec, .5), 1), "recover_p95_min": round(60 * pct(rec, .95), 1),
    "goodput_of_owned_jobs": round(sum(j["productive"] * j["nodes"] for j in ran) /
                                   sum((j["end"] - j["start"]) * j["nodes"] for j in ran if j["result"] in ("succeeded", "infra")), 4),
    "lost_gpu_hours_to_replay": round(sum(j["lost"] * j["nodes"] for j in ran) * GPN),
    "utilisation": round(alloc / (NODES * max(j["end"] for j in jobs)), 3), "by_class": by}))
