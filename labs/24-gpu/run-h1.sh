#!/usr/bin/env bash
# H1 lab: the roofline of a real GPU. Runs h1_bench.py in the PyTorch CUDA image with --gpus all and checks
# relations that the chapter states (memory-bound decode, near-free batching, tensor cores, PCIe far below device
# memory), not absolute numbers, which depend on the card, its power limit and its temperature.
# Needs Docker with GPU support (NVIDIA Container Toolkit on Linux, or Docker Desktop with WSL 2 on Windows) and an
# NVIDIA GPU with at least 6 GiB of memory. About 3 minutes after the image is pulled (the image is several GB).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
IMG=pytorch/pytorch:2.15.0-cuda13.4-cudnn9-runtime@sha256:5f6c9c16762d03d5ca9ea48395a7a46e5ce318e0d6cc4c980d3a336e400c4a05
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info >= (3, 8)' >/dev/null 2>&1 && { PYH=$p; break; }; done
mkdir -p out
TS=$(date +%Y%m%d-%H%M%S)
OUT=out/h1-$TS.json
run() { docker run --rm --gpus all -v "$(winpath "$HERE"):/lab" -w /lab "$IMG" "$@"; }

echo "== the GPU as the driver reports it (nvidia-smi inside the container)"
run nvidia-smi --query-gpu=name,driver_version,memory.total,pcie.link.gen.current,pcie.link.gen.max,pcie.link.width.current,pcie.link.width.max,clocks.max.sm,clocks.max.memory,power.limit,temperature.gpu --format=csv | tr -d '\r' | tee out/h1-$TS-smi.csv
echo "== topology (nvidia-smi topo -m)"
set +e; run nvidia-smi topo -m 2>&1 | tr -d '\r' | tee out/h1-$TS-topo.txt; echo "  exit status: ${PIPESTATUS[0]}" | tee -a out/h1-$TS-topo.txt; set -e

echo "== benchmark (h1_bench.py)"
run python h1_bench.py | tr -d '\r' > "$OUT"
echo "  results: $OUT"

"$PYH" - "$OUT" <<'EOF' > out/h1-$TS-checks.txt
import json, sys
r = json.load(open(sys.argv[1]))
d, th, sw, dec = r['device'], r.get('theoretical') or {}, {x['batch']: x for x in r['batch_sweep']}, r['decode_sim']
bw, f16, f32 = r['bandwidth_gbs'], r['matmul_fp16_tflops'], r['matmul_fp32_tflops']
print('INFO device: %s, %d SMs, %.1f GiB, capability %s, L2 %.1f MiB; torch %s, CUDA runtime %s' % (
    d['name'], d['sms'], d['memory_gib'], d['capability'], d['l2_mib'], r['torch'], r['cuda_runtime']))
print('INFO theoretical DRAM bandwidth: %s' % th)
rbw = r['read_bandwidth_gbs']
print('INFO measured: copy bandwidth %.1f GB/s, read bandwidth %.1f GB/s, PCIe H2D %.1f GB/s, D2H %.1f GB/s, FP16 matmul %.1f TFLOPS, FP32 matmul %.1f TFLOPS'
      % (bw, rbw, r['pcie_h2d_gbs'], r['pcie_d2h_gbs'], f16, f32))
print('INFO ops:byte ratio (measured FP16 TFLOPS / measured GB/s): %.0f FLOP per byte' % (f16 * 1e12 / (bw * 1e9)))
for b, x in sorted(sw.items()):
    print('INFO sweep batch %5d: %8.4f ms  %7.2f TFLOPS  %7.1f GB/s  %6.1f FLOP/B  %8.2f us per row' % (
        b, x['ms'], x['tflops'], x['gbs'], x['flop_per_byte'], x['per_row_us']))
wbytes = dec['weight_gib'] * 2**30
bound = th['peak_gbs'] * 1e9 / wbytes if 'peak_gbs' in th else float('nan')
print('INFO decode sim: %d layers, %.2f GiB weights; batch-1 bound from the theoretical bandwidth %.1f tokens/s, from the measured read bandwidth %.1f'
      % (dec['layers'], dec['weight_gib'], bound, rbw * 1e9 / wbytes))
ratio = f16 * 1e12 / (rbw * 1e9)
knee = min([b for b, x in sw.items() if x['ms'] > 1.25 * sw[1]['ms']] or [0])
print('INFO knee of the sweep (first batch taking over 1.25x the batch-1 time): %d; ops:byte ratio from read bandwidth: %.0f' % (knee, ratio))
for x in dec['steps']:
    print('INFO decode batch %4d: %7.2f ms per step, %9.1f tokens/s, weights read at %6.1f GB/s' % (
        x['batch'], x['step_ms'], x['tokens_per_s'], x['weight_gbs']))
ds = {x['batch']: x for x in dec['steps']}
def check(cond, msg): print(('PASS ' if cond else 'FAIL ') + msg)
if 'peak_gbs' in th:
    check(0.5 * th['peak_gbs'] <= bw <= th['peak_gbs'], 'copy bandwidth %.1f GB/s is 50 to 100%% of the theoretical %.1f GB/s (%.0f%%)'
          % (bw, th['peak_gbs'], 100 * bw / th['peak_gbs']))
else:
    check(False, 'theoretical bandwidth could not be read: %s' % th)
check(r['pcie_h2d_gbs'] * 5 < bw, 'PCIe host-to-device (%.1f GB/s) is less than a fifth of device memory bandwidth (%.1f GB/s): %.0fx slower'
      % (r['pcie_h2d_gbs'], bw, bw / r['pcie_h2d_gbs']))
check(f16 > 2 * f32, 'FP16 matmul (%.1f TFLOPS, tensor cores) is more than twice FP32 (%.1f TFLOPS): %.1fx' % (f16, f32, f16 / f32))
b1 = sw[1]
check(b1['tflops'] < 0.05 * f16, 'batch 1 (matrix-vector) reaches under 5%% of the FP16 matmul rate: %.2f of %.1f TFLOPS (%.1f%%)'
      % (b1['tflops'], f16, 100 * b1['tflops'] / f16))
check(b1['gbs'] >= 0.8 * rbw, 'batch 1 streams the weights at 80%% or more of read bandwidth: %.1f of %.1f GB/s (%.0f%%): memory-bound'
      % (b1['gbs'], rbw, 100 * b1['gbs'] / rbw))
check(sw[8]['ms'] < 1.5 * b1['ms'], 'batch 8 costs under 1.5x the time of batch 1: %.4f vs %.4f ms (%.2fx) for 8x the work'
      % (sw[8]['ms'], b1['ms'], sw[8]['ms'] / b1['ms']))
check(sw[1024]['tflops'] > 10 * b1['tflops'], 'batch 1024 reaches over 10x the TFLOPS of batch 1: %.2f vs %.2f (%.0fx)'
      % (sw[1024]['tflops'], b1['tflops'], sw[1024]['tflops'] / b1['tflops']))
check(knee > 0 and ratio / 2 <= knee <= ratio * 2, 'the sweep turns compute-bound (knee at batch %d) within 2x of the ops:byte ratio (%.0f): arithmetic intensity of x @ W is about the batch'
      % (knee, ratio))
t1 = ds[1]['tokens_per_s']
check(0.6 * bound <= t1 <= bound, 'decode batch 1: %.1f tokens/s is 60 to 100%% of the bound from theoretical bandwidth, %.1f (%.0f%%)'
      % (t1, bound, 100 * t1 / bound))
check(ds[64]['tokens_per_s'] > 20 * t1, 'decode batch 64: %.1f tokens/s, over 20x batch 1 (%.0fx) on the same weights'
      % (ds[64]['tokens_per_s'], ds[64]['tokens_per_s'] / t1))
EOF
sed 's/^/  /' out/h1-$TS-checks.txt
pass=$(grep -c '^PASS' out/h1-$TS-checks.txt || true); fail=$(grep -c '^FAIL' out/h1-$TS-checks.txt || true)
echo; echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
