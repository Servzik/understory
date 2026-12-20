"""H20: run one failure drill: start h20_train.py under torchrun with a fault, optionally watch it from outside, and print
the timeline as one JSON object. Runs inside the container; see run-h20.sh.

  python h20_drill.py NAME [KEY=VALUE ...]     KEY=VALUE are passed to the training job as environment variables;
                                               WATCH=1 adds the external watchdog, KILL=1 lets it act.
"""
import glob
import json
import os
import signal
import subprocess
import sys
import time

name, kv = sys.argv[1], dict(a.split("=", 1) for a in sys.argv[2:])
N, RESTARTS = kv.pop("WORKERS", "8"), kv.pop("RESTARTS", "1")
watch, kill = kv.pop("WATCH", "0") == "1", kv.pop("KILL", "0") == "1"
STALE, STALL = float(kv.pop("STALE", "3")), float(kv.pop("STALL", "5"))
KEEP = kv.pop("KEEP", "0") == "1"                    # keep the checkpoints of an earlier drill with the same name
extra = kv.pop("TORCHRUN", "").split()
OUT = f"/tmp/{name}"
if not KEEP:
    subprocess.run(["rm", "-rf", OUT])
os.makedirs(OUT, exist_ok=True)
if "DAMAGE" in kv:                                   # cut the newest checkpoint in half, as a failed copy would
    newest = sorted(glob.glob(f"{OUT}/ckpt-*.pt"))[-1]
    os.truncate(newest, os.path.getsize(newest) // 2)
    kv.pop("DAMAGE")
for f in glob.glob(f"{OUT}/events-*") + glob.glob(f"{OUT}/heartbeat-*"):
    os.unlink(f)


def beats():
    out = {}
    for f in glob.glob(f"{OUT}/heartbeat-*.json"):
        try:
            b = json.load(open(f))
            out[b["rank"]] = b
        except (ValueError, FileNotFoundError):
            pass
    return out


def diagnose(b, now):
    """Who is holding the job up? Only reads heartbeats. Returns (verdict, ranks) or None while progress is normal."""
    if len(b) < int(N) or len({x["attempt"] for x in b.values()}) > 1:
        return None
    if now - max(x.get("since", now) for x in b.values()) < STALL:
        return None                                  # somebody changed phase recently: the job is moving
    stale = sorted(r for r, x in b.items() if now - x["beat"] > STALE)
    if stale:
        return "process not running", stale
    front = max((x["step"], x["phase"] == "allreduce") for x in b.values())
    behind = sorted(r for r, x in b.items() if (x["step"], x["phase"] == "allreduce") < front)
    return ("alive but never reached the collective", behind) if behind else ("all ranks inside the collective", [])


t0 = time.time()
log = open(f"{OUT}/torchrun.log", "w")
p = subprocess.Popen(["torchrun", "--standalone", "--nproc-per-node", N, "--max-restarts", RESTARTS, *extra,
                      "/lab/h20_train.py"], env={**os.environ, "OUT": OUT, "OMP_NUM_THREADS": "1",
                                              "TORCH_DISABLE_SHARE_RDZV_TCP_STORE": "1", **kv},
                     stdout=log, stderr=subprocess.STDOUT)
verdict, snapshot = None, None
while p.poll() is None:
    time.sleep(0.2)
    if watch and verdict is None:
        b, now = beats(), time.time()
        d = diagnose(b, now)
        if d:
            verdict = {"t": now, "verdict": d[0], "ranks": d[1]}
            snapshot = {r: f"step {x['step']} {x['phase']}, heartbeat {now - x['beat']:.1f} s old"
                        for r, x in sorted(b.items())}
            if kill:
                for r in d[1]:
                    os.kill(b[r]["pid"], signal.SIGKILL)
rc = p.wait()
t_end = time.time()

ev = sorted((json.loads(l) for f in glob.glob(f"{OUT}/events-*.jsonl") for l in open(f)), key=lambda e: e["t"])
first = lambda k, **kw: next((e for e in ev if e["event"] == k and all(e.get(a) == v for a, v in kw.items())), None)
fault, errs = first("fault"), [e for e in ev if e["event"] == "collective_error"]
t1 = [e for e in ev if e["event"] == "training" and e["attempt"] == 1]
done = [e for e in ev if e["event"] == "done"]
last = max(e["attempt"] for e in ev)
r = {"drill": name, "exit": rc, "wall_s": round(t_end - t0, 1), "restarts": last,
     "faults": [e["step"] for e in ev if e["event"] == "fault"],
     "checkpoints_rejected": [e["file"] for e in ev if e["event"] == "checkpoint_rejected"],
     "first_start_from": first("training")["from_step"] if first("training") else None}
if fault:
    rel = lambda e: round(e["t"] - fault["t"], 1)
    r["fault"] = {"kind": fault["fault"], "rank": fault["rank"], "step": fault["step"]}
    r["survivor_errors"] = {"count": len(errs), "first_s": min(map(rel, errs)) if errs else None,
                            "last_s": max(map(rel, errs)) if errs else None,
                            "kinds": sorted({e["error"] for e in errs})[:4]}
    if verdict:
        r["watchdog"] = {"after_s": round(verdict["t"] - fault["t"], 1), "verdict": verdict["verdict"],
                         "ranks": verdict["ranks"], "acted": kill, "snapshot": snapshot}
    again = [e for e in ev if e["event"] == "spawned" and e["attempt"] == 1]
    if again:                                        # the old workers are gone and the first new one exists
        r["respawned_s"] = rel(again[0])
    if t1:
        r["training_again_s"] = rel(t1[0])
        r["resumed_from"] = t1[0]["from_step"]
        r["steps_repeated"] = fault["step"] - t1[0]["from_step"]
if done:
    r["final"] = {"ranks_done": len(done), "loss_rank0": round(next(e["loss"] for e in done if e["rank"] == 0), 6), "weights": sorted({e["weights"] for e in done})}
    ref = "/tmp/clean/final.pt"
    if name != "clean" and os.path.exists(ref):      # how far are the final weights from the uninterrupted run's?
        import torch
        a, b = torch.load(f"{OUT}/final.pt"), torch.load(ref)
        r["final"]["max_weight_diff_vs_clean"] = float((a - b).abs().max())
        r["final"]["max_weight"] = float(b.abs().max())
print("JSON " + json.dumps(r), flush=True)
if os.environ.get("SHOW_LOG"):
    print(open(f"{OUT}/torchrun.log").read()[-int(os.environ["SHOW_LOG"]):])
