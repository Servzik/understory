"""H9: the two halves of training I/O, measured on one GPU, and the traffic of an all-reduce, measured on loopback.

  python h9_train.py loader
      A small CNN training step on the GPU, fed by a Dataset whose __getitem__ costs CPU time (a stand-in for decoding
      and augmenting a sample). Reports the GPU-only step time and the step time with each DataLoader setting
      (num_workers, pin_memory), and the fraction of each step the GPU had work.
  python h9_train.py checkpoint GIB
      A model plus Adam optimizer state of about GIB GiB on the GPU. Times a blocking torch.save, then a save that only
      blocks for the copy to CPU memory and writes from a background thread while training steps continue.
  python h9_train.py allreduce N MIB ITERS
      N processes on CPU with the gloo backend all-reduce a MIB MiB float32 tensor ITERS times; reports time per
      all-reduce and the bytes the loopback interface carried, against the ring formula 2 (N-1)/N x size per rank.
Prints one JSON object.
"""
import json, os, sys, threading, time
import torch

def loader():
    torch.backends.cudnn.benchmark = True
    dev = 'cuda'
    class Slow(torch.utils.data.Dataset):
        def __len__(self): return 100000
        def __getitem__(self, i):
            # about a few milliseconds of CPU work per sample: FFTs over a 256x256 "image", then a crop and a flip
            g = torch.Generator().manual_seed(i)
            x = torch.randn(3, 256, 256, generator=g)
            for _ in range(3):
                x = torch.fft.irfft2(torch.fft.rfft2(x), s=x.shape[-2:])
            x = x[:, 16:240, 16:240]
            if i % 2: x = x.flip(-1)
            return x.contiguous(), i % 10
    model = torch.nn.Sequential(
        torch.nn.Conv2d(3, 64, 3, 2, 1), torch.nn.ReLU(), torch.nn.Conv2d(64, 128, 3, 2, 1), torch.nn.ReLU(),
        torch.nn.Conv2d(128, 256, 3, 2, 1), torch.nn.ReLU(), torch.nn.Conv2d(256, 256, 3, 2, 1), torch.nn.ReLU(),
        torch.nn.AdaptiveAvgPool2d(1), torch.nn.Flatten(), torch.nn.Linear(256, 10)).to(dev)
    opt = torch.optim.SGD(model.parameters(), lr=0.01)
    B = 64
    def step(x, y):
        loss = torch.nn.functional.cross_entropy(model(x), y)
        opt.zero_grad(set_to_none=True); loss.backward(); opt.step()
    # GPU-only: the same batch, already on the GPU
    x = torch.randn(B, 3, 224, 224, device=dev); y = torch.randint(0, 10, (B,), device=dev)
    for _ in range(5): step(x, y)
    torch.cuda.synchronize(); t = time.perf_counter()
    for _ in range(30): step(x, y)
    torch.cuda.synchronize(); gpu_ms = (time.perf_counter() - t) / 30 * 1000
    # per-sample CPU cost in the main process
    ds = Slow(); t = time.perf_counter()
    for i in range(64): ds[i]
    sample_ms = (time.perf_counter() - t) / 64 * 1000
    res = {'cpus': os.cpu_count(), 'batch': B, 'gpu_only_step_ms': round(gpu_ms, 1), 'sample_cpu_ms': round(sample_ms, 2), 'runs': []}
    for workers, pin in ((0, False), (1, False), (2, False), (4, False), (8, False), (16, False), (16, True)):
        dl = torch.utils.data.DataLoader(ds, batch_size=B, shuffle=True, num_workers=workers, pin_memory=pin,
                                         persistent_workers=workers > 0, prefetch_factor=4 if workers else None)
        it = iter(dl)
        for _ in range(3):  # warm up workers
            xb, yb = next(it); step(xb.to(dev, non_blocking=pin), yb.to(dev, non_blocking=pin))
        torch.cuda.synchronize(); t = time.perf_counter(); n = 20
        for _ in range(n):
            xb, yb = next(it); step(xb.to(dev, non_blocking=pin), yb.to(dev, non_blocking=pin))
        torch.cuda.synchronize(); ms = (time.perf_counter() - t) / n * 1000
        res['runs'].append({'num_workers': workers, 'pin_memory': pin, 'step_ms': round(ms, 1),
                            'gpu_busy_pct': round(100 * min(1.0, gpu_ms / ms), 0), 'samples_per_s': round(B / ms * 1000)})
        del it, dl
    return res

def checkpoint(gib):
    dev = 'cuda'
    # parameters P, Adam keeps two moments: about 3 x P x 4 bytes in total
    params = int(gib * 2**30 / 12)
    width = 4096
    layers = max(1, params // (width * width))
    model = torch.nn.Sequential(*[torch.nn.Linear(width, width, bias=False) for _ in range(layers)]).to(dev)
    opt = torch.optim.Adam(model.parameters(), lr=1e-4)
    x = torch.randn(8, width, device=dev)
    def step():
        model(x).sum().backward(); opt.step(); opt.zero_grad(set_to_none=True)
    for _ in range(2): step()
    torch.cuda.synchronize()
    state = lambda: {'model': model.state_dict(), 'opt': opt.state_dict()}
    nbytes = sum(p.numel() * 4 for p in model.parameters()) * 3
    path = '/tmp/ckpt.pt'
    t = time.perf_counter(); torch.save(state(), path); os.sync(); blocking_sync = time.perf_counter() - t
    size = os.path.getsize(path); os.remove(path)
    # steps alone, for comparison
    torch.cuda.synchronize(); t = time.perf_counter()
    for _ in range(10): step()
    torch.cuda.synchronize(); step_ms = (time.perf_counter() - t) / 10 * 1000
    # async: block only for the device-to-host copy, write in a thread while stepping
    t = time.perf_counter()
    cpu = {'model': {k: v.detach().to('cpu') for k, v in model.state_dict().items()},
           'opt': torch.utils._pytree.tree_map(lambda v: v.detach().to('cpu') if torch.is_tensor(v) else v, opt.state_dict())}
    torch.cuda.synchronize(); blocking_async = time.perf_counter() - t
    done = {}
    def write():
        s = time.perf_counter(); torch.save(cpu, path); os.sync(); done['write_s'] = time.perf_counter() - s
    th = threading.Thread(target=write); th.start()
    steps = 0; t = time.perf_counter()
    while th.is_alive():
        step(); torch.cuda.synchronize(); steps += 1
    overlap_s = time.perf_counter() - t
    os.remove(path)
    return {'state_gib': round(nbytes / 2**30, 2), 'file_gib': round(size / 2**30, 2), 'layers': layers,
            'blocking_save_s': round(blocking_sync, 2), 'async_blocking_s': round(blocking_async, 2),
            'async_write_s': round(done['write_s'], 2), 'steps_during_write': steps,
            'step_ms_alone': round(step_ms, 1), 'step_ms_during_write': round(overlap_s / max(steps, 1) * 1000, 1)}

def lo_bytes():
    for line in open('/proc/net/dev'):
        if line.strip().startswith('lo:'):
            f = line.split(':', 1)[1].split()
            return int(f[8])  # transmit bytes
    return 0

def ar_worker(rank, n, mib, iters, q):
    import torch.distributed as dist
    dist.init_process_group('gloo', init_method='tcp://127.0.0.1:29512', rank=rank, world_size=n)
    x = torch.ones(mib * 2**20 // 4)
    dist.all_reduce(x); dist.barrier()
    if rank == 0: b0 = lo_bytes()
    dist.barrier(); t = time.perf_counter()
    for _ in range(iters): dist.all_reduce(x)
    dist.barrier(); el = time.perf_counter() - t
    if rank == 0:
        q.put({'bytes': lo_bytes() - b0, 'seconds': el, 'check': float(x[0])})
    dist.destroy_process_group()

def allreduce(n, mib, iters):
    import torch.multiprocessing as mp
    ctx = mp.get_context('spawn'); q = ctx.Queue()
    ps = [ctx.Process(target=ar_worker, args=(r, n, mib, iters, q)) for r in range(n)]
    for p in ps: p.start()
    r = q.get()
    for p in ps: p.join()
    size = mib * 2**20
    ring_per_rank = 2 * (n - 1) / n * size
    t = r['seconds'] / iters
    return {'ranks': n, 'size_mib': mib, 'iters': iters, 'ms_per_allreduce': round(t * 1000, 1),
            'algbw_gb_s': round(size / t / 1e9, 2), 'busbw_gb_s': round(size / t / 1e9 * 2 * (n - 1) / n, 2),
            'loopback_bytes_per_allreduce_per_rank': round(r['bytes'] / iters / n),
            'ring_bytes_per_rank': round(ring_per_rank), 'ratio_to_ring': round(r['bytes'] / iters / n / ring_per_rank, 3),
            'sum_check': r['check']}

if __name__ == '__main__':
    a = sys.argv[1:]
    if a[0] == 'loader': r = loader()
    elif a[0] == 'checkpoint': r = checkpoint(float(a[1]))
    else: r = allreduce(int(a[1]), int(a[2]), int(a[3]))
    print(json.dumps(r), flush=True)
