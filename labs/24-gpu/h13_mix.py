"""H13: what a training job does to an inference service on the same GPU, and the reverse.

  python h13_mix.py serve SECONDS BATCH [START_AT]
      An "inference service": a stack of 16 FP16 2048x2048 layers run at batch BATCH, one request every 10 ms (a fixed
      arrival rate, so slow requests do not reduce the load). Reports latency percentiles.
  python h13_mix.py train SECONDS [START_AT]
      A "training job": back-to-back FP16 8192x8192 matmuls (forward and two backward-sized products per step).
      Reports steps per second.
  python h13_mix.py both SECONDS BATCH
      Starts both at the same moment in two processes and reports each.
Prints one JSON object.
"""
import json, statistics, subprocess, sys, time
import torch

def wait_until(t):
    if t:
        time.sleep(max(0.0, t - time.time()))

def serve(seconds, batch=1, start_at=None):
    dev = 'cuda'
    torch.manual_seed(0)
    layers = [torch.randn(2048, 2048, device=dev, dtype=torch.float16) * 0.02 for _ in range(16)]
    x0 = torch.randn(batch, 2048, device=dev, dtype=torch.float16)
    def request():
        x = x0
        for w in layers:
            x = torch.relu(x @ w)
        torch.cuda.synchronize()
    for _ in range(50): request()
    wait_until(start_at)
    lat = []
    t_end = time.time() + seconds
    nxt = time.perf_counter()
    while time.time() < t_end:
        nxt += 0.010
        s = time.perf_counter(); request(); lat.append((time.perf_counter() - s) * 1000)
        d = nxt - time.perf_counter()
        if d > 0: time.sleep(d)
        else: nxt = time.perf_counter()   # behind schedule: do not build an unbounded backlog
    lat.sort()
    q = lambda p: round(lat[min(len(lat) - 1, int(p * len(lat)))], 2)
    return {'role': 'serve', 'batch': batch, 'requests': len(lat), 'p50_ms': q(0.50), 'p95_ms': q(0.95), 'p99_ms': q(0.99), 'max_ms': round(lat[-1], 2)}

def train(seconds, start_at=None):
    dev = 'cuda'
    a = torch.randn(8192, 8192, device=dev, dtype=torch.float16)
    b = torch.randn(8192, 8192, device=dev, dtype=torch.float16)
    def step():
        c = a @ b; g1 = c @ b.T; g2 = a.T @ c
        return g1, g2
    for _ in range(3): step()
    torch.cuda.synchronize()
    wait_until(start_at)
    n = 0; t0 = time.time()
    while time.time() - t0 < seconds:
        step(); torch.cuda.synchronize(); n += 1
    el = time.time() - t0
    return {'role': 'train', 'steps': n, 'steps_per_s': round(n / el, 2), 'tflops': round(n * 3 * 2 * 8192**3 / el / 1e12, 1)}

if __name__ == '__main__':
    mode, secs = sys.argv[1], float(sys.argv[2])
    if mode == 'serve': r = serve(secs, int(sys.argv[3]), float(sys.argv[4]) if len(sys.argv) > 4 else None)
    elif mode == 'train': r = train(secs, float(sys.argv[3]) if len(sys.argv) > 3 else None)
    else:
        t = time.time() + 8
        ps = [subprocess.Popen([sys.executable, __file__, 'serve', str(secs), sys.argv[3], str(t)], stdout=subprocess.PIPE, text=True),
              subprocess.Popen([sys.executable, __file__, 'train', str(secs), str(t)], stdout=subprocess.PIPE, text=True)]
        r = {'both': [json.loads(p.communicate()[0]) for p in ps]}
    print(json.dumps(r), flush=True)
