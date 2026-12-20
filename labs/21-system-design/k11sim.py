"""K11: how much of a large training job's time is useful work? Simulation checked against the exact formula for random failures.

A job needs WORK hours of computation on N nodes. Each node is interrupted at random (exponential, MTBF_H hours). After an
interruption: detect it, get a replacement node, restore, then repeat everything since the last checkpoint. A share of
the faults are hangs, which are only noticed after a longer time. All inputs are assumptions to be replaced with your own.

  python k11sim.py            prints one JSON object
"""
import json
import math
import random

# Per node, all unexpected causes. From Meta's Llama 3 paper: 419 unexpected interruptions in 54 days on 16,384 GPUs,
# taken here as 2,048 nodes of 8: 2,048 x 54 x 24 / 419 = 6,335 node-hours each.
MTBF_H = 2048 * 54 * 24 / 419
SAVE_S = 60.0               # time a checkpoint stops training (assumed)
HANG_SHARE = 0.3            # share of faults that hang rather than crash (assumed)
CRASH_DETECT_S, RESTORE_S = 30.0, 300.0


def young(nodes, save_s=SAVE_S):
    """Young's estimate of the best interval between checkpoints: sqrt(2 x save time x time between failures)."""
    return math.sqrt(2 * save_s * MTBF_H * 3600 / nodes)


def estimate(nodes, interval, save_s, hang_s, replace_s):
    """Useful share of wall time, to first order: one minus the checkpoint cost, minus what each failure costs times how
    often failures come. Good while that sum is small."""
    per_failure = interval / 2 + CRASH_DETECT_S * (1 - HANG_SHARE) + hang_s * HANG_SHARE + replace_s + RESTORE_S
    lam = nodes / (MTBF_H * 3600)
    useful = interval / (interval + save_s)
    return useful / (1 + lam * per_failure)


def exact(nodes, interval, save_s, hang_s, replace_s):
    """The same without the approximation. With random (exponential) failures every M seconds and D seconds down after
    each, finishing a stretch of s seconds without a failure takes (M + D)(e^(s/M) - 1) seconds on average."""
    m = MTBF_H * 3600 / nodes
    d = CRASH_DETECT_S * (1 - HANG_SHARE) + hang_s * HANG_SHARE + replace_s + RESTORE_S
    return interval / ((m + d) * math.expm1((interval + save_s) / m))


def simulate(nodes, interval, save_s, hang_s, replace_s, work_h, seed, jobs):
    """Every job is played second by second between events; returns the useful share over all jobs and its parts."""
    rng, lam = random.Random(seed), nodes / (MTBF_H * 3600)
    wall = saved = lost = down = 0.0
    fails = 0
    for _ in range(jobs):
        done, work = 0.0, work_h * 3600                # done: work safe in a checkpoint
        while done < work:
            fail = rng.expovariate(lam)
            # Segments of `interval` work + `save_s` save; the last segment may be shorter and needs no save.
            t, prog = 0.0, done
            while True:
                seg = min(interval, work - prog)
                last = prog + seg >= work
                need = seg + (0 if last else save_s)
                if t + need > fail:
                    break
                t, prog = t + need, prog + seg
                saved += 0 if last else save_s
                if last:
                    break
            done = prog
            if done >= work:
                wall += t
                break
            lost += fail - t
            d = (hang_s if rng.random() < HANG_SHARE else CRASH_DETECT_S) + replace_s + RESTORE_S
            down += d
            wall += fail + d
            fails += 1
    useful = jobs * work_h * 3600
    return {"useful": useful / wall, "saving": saved / wall, "repeated": lost / wall, "down": down / wall,
            "failures_per_job": fails / jobs}


R = lambda d: {k: round(v, 4) for k, v in d.items()}
out = {"assumptions": {"node_mtbf_h": MTBF_H, "save_s": SAVE_S, "hang_share": HANG_SHARE, "crash_detect_s": CRASH_DETECT_S, "restore_s": RESTORE_S}}
BASE = dict(save_s=SAVE_S, hang_s=600.0, replace_s=120.0)
out["scale"] = []
for nodes in (16, 128, 1024):
    i = young(nodes)
    out["scale"].append({"nodes": nodes, "gpus": nodes * 8, "job_mtbf_h": round(MTBF_H / nodes, 2), "interval_min": round(i / 60, 1),
                         "estimate": round(estimate(nodes, i, **BASE), 4), "exact": round(exact(nodes, i, **BASE), 4), **R(simulate(nodes, i, work_h=240, seed=11, jobs=40, **BASE))})
N = 1024
out["choices"] = {}
for name, change, interval in (
        ("as above", {}, None), ("checkpoint every 4 hours", {}, 4 * 3600), ("checkpoint every 5 minutes", {}, 300),
        ("hangs found in 60 s", {"hang_s": 60.0}, None), ("hangs found after 30 min", {"hang_s": 1800.0}, None),
        ("no spare nodes: 1 h for a replacement", {"replace_s": 3600.0}, None),
        ("asynchronous save: 5 s stop", {"save_s": 5.0}, None),
        ("all three fixes: 5 s save, 60 s hang detection, spares", {"save_s": 5.0, "hang_s": 60.0}, None)):
    p = {**BASE, **change}
    i = interval or young(N, p["save_s"])
    out["choices"][name] = {"interval_min": round(i / 60, 1), "estimate": round(estimate(N, i, **p), 4), "exact": round(exact(N, i, **p), 4),
                            **R(simulate(N, i, work_h=240, seed=12, jobs=40, **p))}
print(json.dumps(out))
