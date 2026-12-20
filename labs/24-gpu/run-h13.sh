#!/usr/bin/env bash
# H13 lab: what happens when training and inference share one GPU, measured.
#   1  Training alone: steps per second and TFLOPS
#   2  Light inference (batch 1, 100 requests/s) alone, then sharing the GPU with training
#   3  Heavy inference (batch 512, 100 requests/s) alone, then sharing the GPU with training
# Needs: NVIDIA GPU, Docker with --gpus, the PyTorch image (as H1). About 3 minutes.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
IMG=pytorch/pytorch:2.15.0-cuda13.4-cudnn9-runtime@sha256:5f6c9c16762d03d5ca9ea48395a7a46e5ce318e0d6cc4c980d3a336e400c4a05
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h13-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
W=$(cygpath -w "$HERE" 2>/dev/null || echo "$HERE")
run() { docker run --rm --gpus all -v "$W:/lab:ro" "$IMG" python /lab/h13_mix.py "$@"; }
{ run train 20; run serve 20 1; run both 20 1; run serve 20 512; run both 20 512; } | tee "$OUT/results.jsonl"
"$PY" - "$OUT/results.jsonl" >"$OUT/checks.txt" <<'EOF'
import json, sys
r = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
t0, l0, (l1, tl), h0, (h1, th) = r[0], r[1], r[2]['both'], r[3], r[4]['both']
print('training alone: %.2f steps/s (%.1f TFLOPS)' % (t0['steps_per_s'], t0['tflops']))
for name, a, b, t in (('light (batch 1)', l0, l1, tl), ('heavy (batch 512)', h0, h1, th)):
    print('%s inference: alone p50 %.2f / p99 %.2f ms; shared p50 %.2f / p99 %.2f ms; training while shared %.2f steps/s (%.0f%% of alone)' % (
        name, a['p50_ms'], a['p99_ms'], b['p50_ms'], b['p99_ms'], t['steps_per_s'], 100 * t['steps_per_s'] / t0['steps_per_s']))
checks = [
  ('inference kept its arrival rate alone and shared (at least 1,900 requests in 20 s each)', all(x['requests'] >= 1900 for x in (l0, l1, h0, h1))),
  ('light inference: p99 latency shared stayed under twice its p99 alone', l1['p99_ms'] < 2 * l0['p99_ms']),
  ('light inference: training kept at least 80% of its throughput', tl['steps_per_s'] >= 0.8 * t0['steps_per_s']),
  ('heavy inference: median latency shared at least 1.5x its median alone', h1['p50_ms'] >= 1.5 * h0['p50_ms']),
  ('heavy inference: training lost at least 20% of its throughput', th['steps_per_s'] <= 0.8 * t0['steps_per_s']),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
