"""H18: GPU workloads that all keep the GPU "busy", and the useful work each one does.

  python h18_load.py MODE SECONDS
Modes (each prints one JSON line with the work done per second):
  matmul    fp16 8192 x 8192 matrix multiplications back to back (tensor cores, compute-bound)
  wide      a Triton kernel of fused multiply-adds, one program per 1/32 of the work on every SM (1,152 programs)
  narrow    the same kernel with one program: one SM of 36 busy, the other 35 idle
  copy      copying a 1 GiB tensor back to back (memory-bound)
  stall     matmul for 0.1 s, then 0.1 s of host-side sleep, as a stalled input pipeline would
  launch    a loop of tiny kernels launched one by one from Python (launch-bound)
"""
import json, sys, time
import torch
import triton
import triton.language as tl

mode, secs = sys.argv[1], float(sys.argv[2])
dev = 'cuda'


@triton.jit
def fma_kernel(x_ptr, iters, BLOCK: tl.constexpr):
    pid = tl.program_id(0)
    offs = pid * BLOCK + tl.arange(0, BLOCK)
    a = tl.load(x_ptr + offs)
    for _ in range(iters):
        a = a * 0.999999 + 0.000001   # one fused multiply-add per element per iteration
    tl.store(x_ptr + offs, a)


def run_for(step, work_per_step):
    """Run step() until secs have passed; return work per second, measured with the GPU synchronised."""
    step(); torch.cuda.synchronize()            # warm-up and compile
    out['t_start'] = time.time()
    t0 = time.perf_counter(); n = 0
    while time.perf_counter() - t0 < secs:
        step(); n += 1
        if n % 4 == 0:
            torch.cuda.synchronize()
    torch.cuda.synchronize()
    out['t_end'] = time.time()
    return n * work_per_step / (time.perf_counter() - t0)


out = {'mode': mode, 'seconds': secs, 'sms': torch.cuda.get_device_properties(0).multi_processor_count}
if mode in ('matmul', 'stall'):
    n = 8192
    a = torch.randn(n, n, device=dev, dtype=torch.float16); b = torch.randn(n, n, device=dev, dtype=torch.float16)
    reps = 8
    def mm():
        for _ in range(reps):
            torch.mm(a, b)
    if mode == 'stall':
        done = [0]
        def counted():   # 0.1 s of matmuls, then 0.1 s waiting for the next batch
            t = time.perf_counter()
            while time.perf_counter() - t < 0.1:
                torch.mm(a, b); torch.cuda.synchronize(); done[0] += 1
            time.sleep(0.1)
        counted(); done[0] = 0
        out['t_start'] = time.time()
        t0 = time.perf_counter()
        while time.perf_counter() - t0 < secs:
            counted()
        out['t_end'] = time.time()
        out['tflops'] = done[0] * 2 * n ** 3 / (time.perf_counter() - t0) / 1e12
    else:
        out['tflops'] = run_for(mm, reps * 2 * n ** 3) / 1e12
elif mode in ('wide', 'narrow'):
    BLOCK = 1024
    iters = 200000 if mode == "narrow" else 20000   # narrow: about 1.3 s per launch, so launch gaps do not count
    programs = 1152 if mode == 'wide' else 1
    x = torch.rand(programs * BLOCK, device=dev, dtype=torch.float32)
    step = lambda: fma_kernel[(programs,)](x, iters, BLOCK=BLOCK)
    out['programs'] = programs
    out['tflops'] = run_for(step, 2 * programs * BLOCK * iters) / 1e12
elif mode == 'copy':
    src = torch.empty(1 << 28, device=dev, dtype=torch.float32)   # 1 GiB
    dst = torch.empty_like(src)
    step = lambda: dst.copy_(src)
    out['gb_per_s'] = run_for(step, 2 * src.numel() * 4) / 1e9   # bytes read plus bytes written
elif mode == 'launch':
    x = torch.zeros(1, device=dev)
    def step():
        for _ in range(1000):
            x.add_(1.0)
    out['kernels_per_s'] = run_for(step, 1000)
else:
    sys.exit('unknown mode ' + mode)
print(json.dumps(out))
