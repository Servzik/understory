#!/usr/bin/env bash
# H9 lab: training I/O on one real GPU, and the network traffic of an all-reduce.
#
#   Part 1  Data starvation: a training step fed by DataLoaders with 0 to 16 workers, with and without pinned memory
#   Part 2  Checkpoints: a 3 GiB model+optimizer state saved blocking, then saved with only the copy to CPU blocking
#   Part 3  All-reduce traffic: 2, 4 and 8 gloo processes all-reduce 64 MiB; bytes on loopback against the ring formula
#   Then    Young's checkpoint interval from the measured save cost (computed)
#
# Needs: NVIDIA GPU, Docker with --gpus, the PyTorch image (as H1). About 3 minutes.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
IMG=pytorch/pytorch:2.15.0-cuda13.4-cudnn9-runtime@sha256:5f6c9c16762d03d5ca9ea48395a7a46e5ce318e0d6cc4c980d3a336e400c4a05
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h9-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
W=$(cygpath -w "$HERE" 2>/dev/null || echo "$HERE")
# DataLoader workers pass batches through shared memory: Docker's default /dev/shm (64 MiB) is too small
run() { docker run --rm --gpus all --shm-size=8g -v "$W:/lab:ro" "$IMG" python /lab/h9_train.py "$@"; }

echo "== Part 1: data starvation"; run loader | tee "$OUT/loader.json"
echo "== Part 2: checkpoints"; run checkpoint 3 | tee "$OUT/checkpoint.json"
echo "== Part 3: all-reduce traffic"
for n in 2 4 8; do run allreduce $n 64 5; done | tee "$OUT/allreduce.jsonl"

"$PY" - "$OUT" <<'EOF' | tee "$OUT/summary.txt"
import json, math, sys
d = sys.argv[1]
L = json.load(open(d + '/loader.json')); C = json.load(open(d + '/checkpoint.json'))
A = [json.loads(l) for l in open(d + '/allreduce.jsonl') if l.strip()]
print('GPU-only step %.1f ms; one sample costs %.2f ms of CPU in the main process; %d CPUs' % (L['gpu_only_step_ms'], L['sample_cpu_ms'], L['cpus']))
for r in L['runs']:
    print('  num_workers=%-2d pin_memory=%-5s step %6.1f ms  GPU busy %3.0f%%  %5d samples/s' % (r['num_workers'], r['pin_memory'], r['step_ms'], r['gpu_busy_pct'], r['samples_per_s']))
print('checkpoint %.1f GiB: blocking save %.2f s; async blocks %.2f s, writes %.2f s in the background; step %.1f ms alone, %.1f ms during the write' % (
    C['state_gib'], C['blocking_save_s'], C['async_blocking_s'], C['async_write_s'], C['step_ms_alone'], C['step_ms_during_write']))
for a in A:
    print('all-reduce %d MiB over %d ranks: %.1f ms, algbw %.2f GB/s, busbw %.2f GB/s; loopback %d bytes per rank, ring formula %d (x%.3f)' % (
        a['size_mib'], a['ranks'], a['ms_per_allreduce'], a['algbw_gb_s'], a['busbw_gb_s'], a['loopback_bytes_per_allreduce_per_rank'], a['ring_bytes_per_rank'], a['ratio_to_ring']))
print("Young's interval sqrt(2 x checkpoint cost x MTBF), computed with the measured blocking costs:")
for mtbf_h in (1, 8, 24, 168):
    for name, delta in (('blocking', C['blocking_save_s']), ('async', C['async_blocking_s'])):
        tau = math.sqrt(2 * delta * mtbf_h * 3600)
        print('  job MTBF %4d h, %-8s cost %.2f s: checkpoint every %5.1f min, overhead %.2f%%' % (mtbf_h, name, delta, tau / 60, 100 * delta / tau))
EOF

"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import json, sys
d = sys.argv[1]
L = json.load(open(d + '/loader.json')); C = json.load(open(d + '/checkpoint.json'))
A = [json.loads(l) for l in open(d + '/allreduce.jsonl') if l.strip()]
r = {(x['num_workers'], x['pin_memory']): x for x in L['runs']}
best = max(x['gpu_busy_pct'] for x in L['runs'])
checks = [
  ('one loader worker starves the GPU: busy under 60% of the step', r[(1, False)]['gpu_busy_pct'] < 60),
  ('enough workers keep the GPU busy at least 85% of the step', best >= 85),
  ('four workers deliver at least twice the samples per second of one', r[(4, False)]['samples_per_s'] >= 2 * r[(1, False)]['samples_per_s']),
  ('async checkpoint blocks training for less than half the blocking save', C['async_blocking_s'] < 0.5 * C['blocking_save_s']),
  ('training steps during the background write stay within 15% of normal', C['step_ms_during_write'] <= 1.15 * C['step_ms_alone'] and C['steps_during_write'] > 0),
  ('all-reduce results are correct (sum of ones over N ranks, 6 times)', all(a['sum_check'] == a['ranks'] ** 6 for a in A)),
  ('loopback bytes per rank match the ring formula 2(N-1)/N x size within 2%', all(abs(a['ratio_to_ring'] - 1) < 0.02 for a in A)),
  ('bytes per rank grow with N towards 2 x size', A[0]['loopback_bytes_per_allreduce_per_rank'] < A[1]['loopback_bytes_per_allreduce_per_rank'] < A[2]['loopback_bytes_per_allreduce_per_rank'] < 2 * 64 * 2**20),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
