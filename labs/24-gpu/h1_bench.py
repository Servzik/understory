"""H1: measure the roofline of the GPU in this machine with PyTorch (runs inside the PyTorch CUDA container).

Prints JSON with:
  device       name, SM count, memory, compute capability
  bandwidth    device-memory copy bandwidth (GB/s, read + write counted) and read-only bandwidth (a sum)
  theoretical  peak DRAM bandwidth from the CUDA device attributes
  pcie         host-to-device and device-to-host copy bandwidth from pinned memory (GB/s)
  matmul       dense FP16 and FP32 matrix multiply throughput (TFLOPS)
  batch_sweep  y = x @ W for a fixed FP16 weight matrix and batch 1..1024: time, achieved TFLOPS and GB/s, arithmetic
               intensity. Batch 1 is the shape of LLM decoding (one token per sequence): it reads every weight once.
  decode_sim   24 such layers applied in sequence at batch 1..256: time per step and tokens per second
Timing uses CUDA events after warm-up; each value is the median of several repetitions.
"""
import json, statistics, sys
import torch

assert torch.cuda.is_available(), 'no CUDA device visible to PyTorch'
dev = torch.device('cuda')
p = torch.cuda.get_device_properties(0)


def timed(fn, reps=20, warm=5):
    for _ in range(warm):
        fn()
    torch.cuda.synchronize()
    out = []
    for _ in range(reps):
        a, b = torch.cuda.Event(enable_timing=True), torch.cuda.Event(enable_timing=True)
        a.record(); fn(); b.record(); torch.cuda.synchronize()
        out.append(a.elapsed_time(b) / 1000.0)
    return statistics.median(out)


def theoretical_bandwidth():
    """Peak DRAM bandwidth from the CUDA device attributes, as the CUDA Best Practices Guide computes it:
    memory clock (kHz) x bus width (bits) / 8 x 2 (double data rate). Read through the CUDA runtime that PyTorch
    loaded (found in /proc/self/maps), so the numbers come from the driver, not from a table."""
    import ctypes
    lib = None
    for line in open('/proc/self/maps'):
        if 'libcudart' in line:
            lib = line.split()[-1]
            break
    if not lib:
        return None
    rt = ctypes.CDLL(lib)
    def attr(code):
        v = ctypes.c_int()
        assert rt.cudaDeviceGetAttribute(ctypes.byref(v), code, 0) == 0
        return v.value
    clock_khz, bus_bits = attr(36), attr(37)   # cudaDevAttrMemoryClockRate, cudaDevAttrGlobalMemoryBusWidth
    return {'memory_clock_mhz': clock_khz // 1000, 'bus_width_bits': bus_bits,
            'peak_gbs': round(clock_khz * 1e3 * bus_bits / 8 * 2 / 1e9, 1), 'runtime_library': lib.rsplit('/', 1)[-1]}


res = {'torch': torch.__version__, 'cuda_runtime': torch.version.cuda,
       'device': {'name': p.name, 'sms': p.multi_processor_count, 'memory_gib': round(p.total_memory / 2**30, 2),
                  'capability': '%d.%d' % (p.major, p.minor), 'l2_mib': round(getattr(p, 'L2_cache_size', 0) / 2**20, 1)}}
torch.zeros(1, device=dev)          # initialise the CUDA context so the runtime library is mapped
try:
    res['theoretical'] = theoretical_bandwidth()
except Exception as e:              # report, do not invent
    res['theoretical'] = {'error': repr(e)}

# device memory bandwidth: copy 1 GiB (reads 1 GiB, writes 1 GiB)
n = 2**30 // 4
src = torch.empty(n, dtype=torch.float32, device=dev); dst = torch.empty_like(src)
t = timed(lambda: dst.copy_(src))
res['bandwidth_gbs'] = round(2 * n * 4 / t / 1e9, 1)
# read-only bandwidth: a sum reads 1 GiB and writes 4 bytes (no read/write turnaround on the memory bus)
t = timed(lambda: src.sum())
res['read_bandwidth_gbs'] = round(n * 4 / t / 1e9, 1)
del src, dst

# PCIe: pinned host <-> device, 512 MiB
h = torch.empty(2**27, dtype=torch.float32).pin_memory(); d = torch.empty(2**27, dtype=torch.float32, device=dev)
res['pcie_h2d_gbs'] = round(h.numel() * 4 / timed(lambda: d.copy_(h, non_blocking=True), reps=10) / 1e9, 1)
res['pcie_d2h_gbs'] = round(h.numel() * 4 / timed(lambda: h.copy_(d, non_blocking=True), reps=10) / 1e9, 1)
del h, d

# dense matmul throughput
for name, dt, size in (('fp16', torch.float16, 8192), ('fp32', torch.float32, 4096)):
    a = torch.randn(size, size, dtype=dt, device=dev); b = torch.randn(size, size, dtype=dt, device=dev)
    t = timed(lambda: a @ b, reps=10)
    res['matmul_%s_tflops' % name] = round(2 * size**3 / t / 1e12, 1)
    del a, b

# batch sweep: W is 8192 x 8192 FP16 (128 MiB), like one large layer of a model
k = 8192
W = torch.randn(k, k, dtype=torch.float16, device=dev)
sweep = []
for batch in (1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024):
    x = torch.randn(batch, k, dtype=torch.float16, device=dev)
    t = timed(lambda: x @ W, reps=30)
    flops = 2 * batch * k * k
    bytes_moved = (k * k + 2 * batch * k) * 2          # weights once, input and output
    sweep.append({'batch': batch, 'ms': round(t * 1000, 4), 'tflops': round(flops / t / 1e12, 2),
                  'gbs': round(bytes_moved / t / 1e9, 1), 'flop_per_byte': round(flops / bytes_moved, 1),
                  'per_row_us': round(t * 1e6 / batch, 2)})
res['batch_sweep'] = sweep
del W

# decode simulation: a stack of 24 such layers (3 GiB of FP16 weights, far larger than L2) applied one after the
# other, as one decode step of a model applies every layer to the newest token of each sequence. One step reads all
# weights once whatever the batch, so the bound for batch 1 is bandwidth / weight bytes. (No attention or KV cache:
# this isolates the weight-reading part of decoding.)
layers = [torch.randn(k, k, dtype=torch.float16, device=dev) / k ** 0.5 for _ in range(24)]   # scaled: no overflow
weight_bytes = sum(t.numel() * 2 for t in layers)
def step(x):
    for w in layers:
        x = x @ w
    return x
dec = []
for batch in (1, 8, 32, 64, 128, 256):
    x = torch.randn(batch, k, dtype=torch.float16, device=dev) * 0.01
    t = timed(lambda: step(x), reps=15, warm=3)
    dec.append({'batch': batch, 'step_ms': round(t * 1000, 2), 'tokens_per_s': round(batch / t, 1),
                'weight_gbs': round(weight_bytes / t / 1e9, 1)})
res['decode_sim'] = {'weight_gib': round(weight_bytes / 2**30, 2), 'layers': len(layers),
                     'steps': dec}
json.dump(res, sys.stdout, indent=1)
