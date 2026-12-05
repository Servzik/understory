"""H10: one slow rank in a synchronous job, and how per-rank timing finds it.

  python h10_straggler.py N STEPS SLOW_RANK BASE_MS SLOW_MS
N processes (gloo, CPU) each do BASE_MS of "compute" per step (SLOW_RANK does SLOW_MS; -1 for none), then all-reduce
4 MiB of "gradients". Every rank records its compute time and its whole step time. Prints one JSON object with the
per-rank medians.
"""
import json, statistics, sys, time
import torch
import torch.distributed as dist
import torch.multiprocessing as mp

def spin(ms):
    end = time.perf_counter() + ms / 1000
    x = 0
    while time.perf_counter() < end:
        x += 1
    return x

def worker(rank, n, steps, slow, base, slow_ms, q):
    dist.init_process_group('gloo', init_method='tcp://127.0.0.1:29513', rank=rank, world_size=n)
    g = torch.ones(2**20)
    dist.all_reduce(g); dist.barrier()
    comp, step = [], []
    for _ in range(steps):
        t0 = time.perf_counter()
        spin(slow_ms if rank == slow else base)
        t1 = time.perf_counter()
        dist.all_reduce(g)
        t2 = time.perf_counter()
        comp.append((t1 - t0) * 1000); step.append((t2 - t0) * 1000)
    q.put((rank, statistics.median(comp), statistics.median(step)))
    dist.destroy_process_group()

if __name__ == '__main__':
    n, steps, slow, base, slow_ms = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3]), float(sys.argv[4]), float(sys.argv[5])
    ctx = mp.get_context('spawn'); q = ctx.Queue()
    ps = [ctx.Process(target=worker, args=(r, n, steps, slow, base, slow_ms, q)) for r in range(n)]
    for p in ps: p.start()
    res = sorted(q.get() for _ in range(n))
    for p in ps: p.join()
    comp = [round(c, 1) for _, c, _ in res]; step = [round(s, 1) for _, _, s in res]
    wait = [round(s - c, 1) for _, c, s in res]
    med = statistics.median(comp)
    suspect = max(range(n), key=lambda r: comp[r])
    print(json.dumps({'ranks': n, 'slow_rank': slow, 'compute_ms': comp, 'step_ms': step, 'wait_ms': wait,
                      'suspect': suspect if comp[suspect] > 1.3 * med else None,
                      'suspect_ratio': round(comp[suspect] / med, 2)}))
