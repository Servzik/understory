"""H20: a small DDP training job that checkpoints, restores and can be broken on purpose. Run under torchrun.

CPU processes and the gloo backend. One "worker" stands in for one GPU. Each step is padded with a sleep (STEP_MS) so
that a step takes a realistic share of the failure timeline; the padding is the simulated part, the collectives,
timeouts, signals, restarts and checkpoint files are real.

Every worker writes heartbeat-<rank>.json: a background thread refreshes `beat` every 0.5 s, and the training loop
writes the step and the phase it is in ("compute", "allreduce", "checkpoint"). The launcher, the fault injector and the
watchdog (h20_drill.py) read them.
"""
import datetime
import hashlib
import json
import os
import signal
import sys
import threading
import time

with open(f"{os.environ['OUT']}/events-{os.environ['RANK']}.jsonl", "a") as _f:      # before the slow imports
    _f.write(json.dumps({"t": time.time(), "rank": int(os.environ["RANK"]), "event": "spawned",
                         "attempt": int(os.environ.get("TORCHELASTIC_RESTART_COUNT", "0"))}) + "\n")

import torch
import torch.distributed as dist
from torch.nn.parallel import DistributedDataParallel as DDP

E = os.environ.get
OUT, STEPS, EVERY = E("OUT"), int(E("STEPS", "120")), int(E("CKPT_EVERY", "20"))
STEP_MS, TIMEOUT = float(E("STEP_MS", "50")), float(E("PG_TIMEOUT", "15"))
RESTORE = E("RESTORE", "full")                       # full | weights-only
SAFE = E("SAFE_CKPT", "1") == "1"                    # 0: write straight to the final name, no checksum
WARMUP = E("WARMUP", "0") == "1"                     # 1: see below, after DDP(net)
REPEAT = E("REPEAT", "0") == "1"                     # 1: the fault comes back after every restart, like a real bug
FAULT, FAULT_RANK, FAULT_STEP = E("FAULT", "none"), int(E("FAULT_RANK", "3")), int(E("FAULT_STEP", "70"))
rank, world, attempt = int(E("RANK")), int(E("WORLD_SIZE")), int(E("TORCHELASTIC_RESTART_COUNT", "0"))
torch.set_num_threads(1)

state = {"rank": rank, "pid": os.getpid(), "attempt": attempt, "step": -1, "phase": "start"}


def put(path, text):
    tmp = f"{path}.{os.getpid()}.{threading.get_ident()}.tmp"
    with open(tmp, "w") as f:
        f.write(text)
    os.replace(tmp, path)


def event(kind, **kw):
    with open(f"{OUT}/events-{rank}.jsonl", "a") as f:
        f.write(json.dumps({"t": time.time(), "rank": rank, "attempt": attempt, "event": kind, **kw}) + "\n")


def beat():
    while True:
        put(f"{OUT}/heartbeat-{rank}.json", json.dumps({**state, "beat": time.time()}))
        time.sleep(0.5)


def phase(step, name):
    state.update(step=step, phase=name, since=time.time())
    put(f"{OUT}/heartbeat-{rank}.json", json.dumps({**state, "beat": time.time()}))


def save(step, net, opt):
    """Write to a temporary name, flush to disk, then rename: a reader sees a whole file or no file. The checksum goes in
    a second file written last, so a checkpoint without one is not a checkpoint."""
    path = f"{OUT}/ckpt-{step:06d}.pt"
    target = path + ".tmp" if SAFE else path
    torch.save({"step": step, "model": net.state_dict(), "opt": opt.state_dict()}, target)
    if FAULT == "kill-in-save" and attempt == 0 and step > FAULT_STEP:
        os.truncate(target, os.path.getsize(target) // 2)      # half written, then the worker dies
        event("fault", fault=FAULT, step=step)
        os.kill(os.getpid(), signal.SIGKILL)
    if not SAFE:
        return
    with open(path + ".tmp", "rb+") as f:
        digest = hashlib.sha256(f.read()).hexdigest()
        os.fsync(f.fileno())
    os.replace(path + ".tmp", path)
    put(path + ".sha256", digest)


def newest_valid():
    """Newest checkpoint whose checksum matches. Damaged ones are reported and skipped."""
    for name in sorted((n for n in os.listdir(OUT) if n.startswith("ckpt-") and n.endswith(".pt")), reverse=True):
        path = f"{OUT}/{name}"
        if not SAFE:
            return path
        try:
            ok = hashlib.sha256(open(path, "rb").read()).hexdigest() == open(path + ".sha256").read()
        except FileNotFoundError:
            ok = False
        if ok:
            return path
        event("checkpoint_rejected", file=name)
    return None


event("start", pid=os.getpid())
threading.Thread(target=beat, daemon=True).start()
dist.init_process_group("gloo", timeout=datetime.timedelta(seconds=TIMEOUT))
torch.manual_seed(0)
net = torch.nn.Sequential(torch.nn.Linear(64, 512), torch.nn.ReLU(), torch.nn.Linear(512, 1))
opt = torch.optim.Adam(net.parameters(), lr=1e-3)

# Rank 0 chooses the checkpoint and tells everyone, so that no two ranks can restore different steps.
choice = [newest_valid() if rank == 0 else None]
dist.broadcast_object_list(choice, src=0)
start = 0
if choice[0]:
    ck = torch.load(choice[0], map_location="cpu", weights_only=True)
    net.load_state_dict(ck["model"])
    if RESTORE == "full":
        opt.load_state_dict(ck["opt"])
    start = ck["step"]
ddp = DDP(net)
if WARMUP and start:
    # DDP rebuilds its gradient buckets after the first backward pass. Spend that pass on throwaway data, then put the
    # restored weights back, so the first real step uses the same buckets an uninterrupted run would use here.
    kept = {k: v.clone() for k, v in net.state_dict().items()}
    for _ in range(2):
        ddp(torch.zeros(32, 64)).sum().backward()
    net.load_state_dict(kept)
event("training", from_step=start, checkpoint=choice[0] and os.path.basename(choice[0]))

truth = torch.randn(64, 1, generator=torch.Generator().manual_seed(1))
loss = None
for step in range(start, STEPS):
    phase(step, "compute")
    # The data for (step, rank) is a pure function of both, so a restart resumes the data stream exactly.
    g = torch.Generator().manual_seed(1000 * step + rank)
    x = torch.randn(32, 64, generator=g)
    y = x @ truth
    time.sleep(STEP_MS / 1000)
    if FAULT not in ("none", "kill-in-save") and (attempt == 0 or REPEAT) and rank == FAULT_RANK and step == FAULT_STEP:
        event("fault", fault=FAULT, step=step)
        if FAULT == "kill":
            os.kill(os.getpid(), signal.SIGKILL)
        elif FAULT == "freeze":
            os.kill(os.getpid(), signal.SIGSTOP)     # every thread stops, the process still exists
        elif FAULT == "stuck":
            while True:                              # training thread stuck, heartbeat thread still running
                time.sleep(1)
        elif FAULT == "bug":
            raise ValueError("bad batch")
    opt.zero_grad()
    phase(step, "allreduce")
    try:
        loss = torch.nn.functional.mse_loss(ddp(x), y)
        loss.backward()
    except RuntimeError as e:
        event("collective_error", step=step, error=str(e).split("\n")[0][:200])
        raise
    opt.step()
    if rank == 0 and (step + 1) % EVERY == 0:
        phase(step, "checkpoint")
        save(step + 1, net, opt)
        event("checkpoint", step=step + 1)

flat = torch.cat([p.detach().reshape(-1) for p in net.parameters()])
if rank == 0:
    torch.save(flat, f"{OUT}/final.pt")
event("done", step=STEPS, loss=loss.item(), weights=hashlib.sha256(flat.numpy().tobytes()).hexdigest()[:16])
dist.destroy_process_group()
