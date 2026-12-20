"""H19: PyTorch distributed basics on CPU processes with the gloo backend. Run under torchrun; see run-h19.sh.

Each mode prints one JSON object from rank 0. No GPU and no NCCL: what carries over is the programming model (ranks,
process groups, collectives, DDP), not the speed.
"""
import datetime
import json
import os
import sys
import time

import torch
import torch.distributed as dist
from torch.nn.parallel import DistributedDataParallel as DDP
from torch.utils.data.distributed import DistributedSampler

MODE = sys.argv[1]
TIMEOUT = float(os.environ.get("PG_TIMEOUT", "60"))
torch.set_num_threads(1)
t0 = time.time()
dist.init_process_group("gloo", timeout=datetime.timedelta(seconds=TIMEOUT))
rank, world = dist.get_rank(), dist.get_world_size()


def gather(obj):
    out = [None] * world
    dist.all_gather_object(out, obj)
    return out


def emit(**kw):
    if rank == 0:
        print("JSON " + json.dumps({"mode": MODE, "world": world, **kw}), flush=True)


def mlp(width=256):
    return torch.nn.Sequential(torch.nn.Linear(64, width), torch.nn.ReLU(), torch.nn.Linear(width, width),
                               torch.nn.ReLU(), torch.nn.Linear(width, 1))


def flat(model, grad=False):
    return torch.cat([(p.grad if grad else p.detach()).reshape(-1) for p in model.parameters()])


if MODE == "env":
    keys = ["RANK", "LOCAL_RANK", "WORLD_SIZE", "LOCAL_WORLD_SIZE", "GROUP_RANK", "MASTER_PORT",
            "TORCHELASTIC_RESTART_COUNT", "TORCHELASTIC_MAX_RESTARTS"]
    emit(ranks=gather({k: os.environ.get(k) for k in keys}), init_s=round(time.time() - t0, 2))

elif MODE == "grads":
    # Every rank starts from different weights on purpose: DDP broadcasts rank 0's at construction.
    torch.manual_seed(rank)
    net = mlp()
    before = gather(round(flat(net).sum().item(), 4))
    ddp = DDP(net)
    after = gather(round(flat(net).sum().item(), 4))
    g = torch.Generator().manual_seed(0)
    x, y = torch.randn(32 * world, 64, generator=g), torch.randn(32 * world, 1, generator=g)
    torch.nn.functional.mse_loss(ddp(x[rank::world]), y[rank::world]).backward()
    mine = flat(net, grad=True)
    # The same batch in one process, from the same weights.
    solo = mlp()
    solo.load_state_dict(net.state_dict())
    torch.nn.functional.mse_loss(solo(x), y).backward()
    ref = flat(solo, grad=True)
    emit(weights_before=before, weights_after=after,
         grad_max_abs_diff=max(gather((mine - ref).abs().max().item())), grad_max_abs=ref.abs().max().item())

elif MODE == "groups":
    # Two sub-groups. Every rank must call new_group for every group, in the same order, even if it is not a member.
    half = world // 2
    a, b = dist.new_group(list(range(half))), dist.new_group(list(range(half, world)))
    t = torch.tensor([float(rank)])
    dist.all_reduce(t, group=a if rank < half else b)
    w = torch.tensor([float(rank)])
    dist.all_reduce(w)
    emit(group_sums=gather(t.item()), world_sums=gather(w.item()))

elif MODE == "sampler":
    data = list(range(20))

    def epoch(s, e, call):
        if call:
            s.set_epoch(e)
        return list(s)

    out = {}
    for call in (False, True):
        s = DistributedSampler(data, shuffle=True, seed=7)
        out["set_epoch" if call else "no_set_epoch"] = [gather(epoch(s, e, call)) for e in (0, 1)]
    emit(**out)

elif MODE == "scale":
    # Fixed batch per worker. Rank 0 times whole steps and the same step without gradient synchronisation.
    torch.manual_seed(0)
    ddp = DDP(mlp(1024))
    opt = torch.optim.SGD(ddp.parameters(), lr=0.01)
    x, y = torch.randn(256, 64), torch.randn(256, 1)

    def step():
        opt.zero_grad()
        torch.nn.functional.mse_loss(ddp(x), y).backward()

    def timed(n, sync):
        ts = []
        for _ in range(n):
            dist.barrier()
            s = time.perf_counter()
            if sync:
                step()
            else:
                with ddp.no_sync():
                    step()
            ts.append(time.perf_counter() - s)
        return sorted(ts)[n // 2] * 1000

    timed(10, True)
    local, full = timed(40, False), timed(40, True)
    emit(params=sum(p.numel() for p in ddp.parameters()), local_ms=round(local, 2), synced_ms=round(full, 2),
         samples_per_s=round(256 * world / (full / 1000)))

elif MODE in ("uneven", "join"):
    # Rank 1 has 3 batches, everyone else has 5.
    torch.manual_seed(0)
    ddp = DDP(mlp())
    n = 3 if rank == 1 else 5
    done, err, start = 0, None, time.time()

    def loop():
        global done
        for _ in range(n):
            torch.nn.functional.mse_loss(ddp(torch.randn(8, 64)), torch.randn(8, 1)).backward()
            done += 1

    try:
        if MODE == "join":
            with ddp.join():
                loop()
        else:
            loop()
            if rank == 1:
                time.sleep(TIMEOUT + 5)      # finished its data, still alive, issues no collective
    except RuntimeError as e:
        err = str(e).split("\n")[0][:160]
    sys.stdout.write("RANK " + json.dumps({"mode": MODE, "rank": rank, "steps": done, "seconds": round(time.time() - start, 1),
                                "error": err}) + "\n")
    sys.stdout.flush()
    os._exit(0)

elif MODE == "mismatch":
    # Two ranks call different collectives. TORCH_DISTRIBUTED_DEBUG=DETAIL checks every call before running it.
    start, err = time.time(), None
    try:
        t = torch.ones(4)
        dist.all_reduce(t) if rank != 1 else dist.broadcast(t, 0)
    except RuntimeError as e:
        err = str(e)
    sys.stdout.write("RANK " + json.dumps({"mode": MODE, "rank": rank, "seconds": round(time.time() - start, 1),
                                "debug": os.environ.get("TORCH_DISTRIBUTED_DEBUG"), "error": err and err[:700]}) + "\n")
    sys.stdout.flush()
    os._exit(0)

dist.destroy_process_group()
