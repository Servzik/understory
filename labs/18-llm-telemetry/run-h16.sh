#!/usr/bin/env bash
# H16 lab: what an inference replica's cold start is made of, and which signal says "add a replica".
# vLLM v0.34.0 serving Qwen2.5-0.5B-Instruct on the lab GPU, as in labs/24-gpu (H14, H15).
#
#   Part 1  Cold start, five ways: default; with an empty compile-cache volume (filled); with that cache reused; reused
#           plus --kv-cache-memory (no memory profiling); --enforce-eager (no compile, no CUDA graphs). For each: time
#           to ready and the phases from vLLM's own timestamps, and time per output token afterwards.
#   Part 2  Scaling signals: 1,175-token prompts at 8, 64, 128 and 256 requests/s while sampling GPU utilisation,
#           running and waiting requests and KV-cache use every second.
#
# Needs: NVIDIA GPU with 8 GB, Docker with --gpus, the H14 image and weights (labs/24-gpu/run-h14.sh first).
# About 10 minutes. Writes out/h16-<timestamp>/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
IMG=vllm/vllm-openai:v0.34.0@sha256:20fdb089454afbb324efa4110a2c025ff7b27cc1a086e07aa580b18df8ad1ce1
MODEL=Qwen/Qwen2.5-0.5B-Instruct
REV=7ae557604adf67be50417f59c2c2f167def9a775
PORT=18000 U=http://127.0.0.1:18000
BENCH=../24-gpu/h15_bench.py   # relative: the script runs from its own folder
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h16-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
BASE=(--model "$MODEL" --revision "$REV" --max-model-len 4096 --gpu-memory-utilization 0.6)

start() { # start <tag> <docker extra args as one string> -- <vllm extra args...>
  local tag=$1 dextra=$2; shift 2
  docker rm -f h16-vllm >/dev/null 2>&1 || true
  local t0; t0=$(date +%s%3N)
  docker run -d --name h16-vllm --gpus all --ipc=host -p 127.0.0.1:$PORT:8000 -v hf-cache:/root/.cache/huggingface $dextra "$IMG" "${BASE[@]}" "$@" >/dev/null
  for i in $(seq 1 600); do
    curl -sf "$U/health" >/dev/null 2>&1 && break
    docker ps --filter name=h16-vllm --format '{{.Status}}' | grep -q Up || { docker logs h16-vllm 2>&1 | tail -20; echo "UNEXPECTED: server exited"; exit 1; }
    sleep 0.25
  done
  local t1; t1=$(date +%s%3N)
  echo "$tag ready_ms=$(( t1 - t0 ))" >>"$OUT/ready.txt"
  docker logs -t h16-vllm >"$OUT/server-$tag.log" 2>&1
  "$PY" "$BENCH" burst "$U" "$MODEL" 1 20 128 >"$OUT/stream-$tag.json"   # one request after start: its time per token
  echo "  $tag: ready after $(( (t1 - t0) / 1000 )) s"
}

echo "== Part 1: cold start"
docker volume rm -f h16-vllm-cache >/dev/null 2>&1 || true
start default ""
start cache-fill "-v h16-vllm-cache:/root/.cache/vllm"
start cache-reuse "-v h16-vllm-cache:/root/.cache/vllm"
KVMEM=$(grep -o -- '--kv-cache-memory=[0-9]*' "$OUT/server-cache-reuse.log" | sed -n 1p | cut -d= -f2)
echo "kv_cache_memory=$KVMEM" >>"$OUT/ready.txt"
start cache-reuse-kvmem "-v h16-vllm-cache:/root/.cache/vllm" --kv-cache-memory "$KVMEM"
start eager "" --enforce-eager

echo "== Part 2: scaling signals"
start signals "-v h16-vllm-cache:/root/.cache/vllm"
sample() { # sample <seconds> <file>: one line per second
  local end=$(( $(date +%s) + $1 ))
  while [ "$(date +%s)" -lt "$end" ]; do
    local util m
    util=$(docker exec h16-vllm nvidia-smi --query-gpu=utilization.gpu --format=csv,noheader,nounits 2>/dev/null | tr -d ' \r')
    m=$(curl -s "$U/metrics" | grep -E '^vllm:(num_requests_running|num_requests_waiting|kv_cache_usage_perc)\{' | awk '{n=$1; sub(/\{.*/, "", n); v[n]+=$2} END {printf "%s %s %s", v["vllm:num_requests_running"], v["vllm:num_requests_waiting"], v["vllm:kv_cache_usage_perc"]}')
    echo "$(date +%s) $util $m" >>"$2"
    sleep 1
  done
}
for r in 8 64 128 256; do
  sample 17 "$OUT/signals-$r.txt" &
  SP=$!
  "$PY" "$BENCH" rate "$U" "$MODEL" $r 15 1000 64 >"$OUT/load-$r.json"
  wait $SP || true
done
docker rm -f h16-vllm >/dev/null

"$PY" - "$OUT" <<'EOF' | tee "$OUT/summary.txt"
import json, re, statistics, sys, datetime
d = sys.argv[1]
ready = dict(l.split(' ')[0:2] for l in open(d + '/ready.txt') if 'ready_ms' in l)
ready = {k: int(v.split('=')[1]) / 1000 for k, v in ready.items()}
def ts(line):
    return datetime.datetime.fromisoformat(line.split(' ', 1)[0].replace('Z', '+00:00')[:26] + '+00:00')
print('Part 1: cold start (seconds)')
print('%-18s %6s %8s %8s %8s %8s %8s %9s' % ('variant', 'ready', 'to engine', 'weights', 'compile', 'graphs', 'engine', 'ms/token'))
rows = {}
for tag in ('default', 'cache-fill', 'cache-reuse', 'cache-reuse-kvmem', 'eager'):
    lines = open('%s/server-%s.log' % (d, tag), encoding='utf-8', errors='replace').read().splitlines()
    first = ts(lines[0])
    eng = next((ts(l) for l in lines if 'Initializing a V1 LLM engine' in l), None)
    g = lambda pat: (lambda m: float(m.group(1)) if m else 0.0)(re.search(pat, '\n'.join(lines)))
    r = {'ready': ready[tag], 'to_engine': (eng - first).total_seconds() if eng else None,
         'weights': g(r'Model loading took [\d.]+ GiB memory and ([\d.]+) seconds'), 'compile': g(r'torch\.compile took ([\d.]+) s'),
         'graphs': g(r'Graph capturing finished in (\d+) secs'), 'engine': g(r'init engine .* took ([\d.]+) s'),
         'compile_loaded': bool(re.search(r'Directly load|loaded AOT|from the cache', '\n'.join(lines), re.I)),
         'tpot': json.load(open('%s/stream-%s.json' % (d, tag)))['total_ms']['p50'] / 128}
    rows[tag] = r
    print('%-18s %6.1f %8.1f %8.1f %8.1f %8.0f %8.1f %9.2f%s' % (tag, r['ready'], r['to_engine'] or -1, r['weights'], r['compile'], r['graphs'], r['engine'], r['tpot'], '  (compile cache loaded)' if r['compile_loaded'] else ''))
print('Part 2: signals by request rate (medians over the run)')
sig = {}
for rate in (8, 64, 128, 256):
    s = [l.split() for l in open('%s/signals-%d.txt' % (d, rate)) if len(l.split()) >= 5]
    load = json.load(open('%s/load-%d.json' % (d, rate)))
    med = lambda i: statistics.median(float(x[i]) for x in s if x[i] not in ('', 'nan'))
    sig[rate] = {'gpu_util': med(1), 'running': med(2), 'waiting': med(3), 'kv': med(4), 'waiting_max': max(float(x[3]) for x in s),
                 'ttft_p50': load['ttft_ms']['p50'], 'queue_ms': load['queue_time_mean_ms'], 'tps': load['gen_tokens_per_s']}
    v = sig[rate]
    print('  %4d req/s: GPU util %5.0f%%  running %5.0f  waiting %6.0f (max %5.0f)  KV %5.1f%%  TTFT p50 %8.1f ms  queue %7.1f ms  %5.0f tok/s' % (
        rate, v['gpu_util'], v['running'], v['waiting'], v['waiting_max'], 100 * v['kv'], v['ttft_p50'], v['queue_ms'], v['tps']))
json.dump({'cold': rows, 'signals': sig}, open(d + '/facts.json', 'w'), indent=1)
EOF

"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import json, sys
f = json.load(open(sys.argv[1] + '/facts.json')); c, s = f['cold'], f['signals']
checks = [
  ('every variant became ready', all(v['ready'] > 0 for v in c.values())),
  ('a reused compile cache cut the compile phase at least in half', c['cache-reuse']['compile'] <= 0.5 * c['cache-fill']['compile']),
  ('a reused compile cache made the replica ready sooner than the default', c['cache-reuse']['ready'] < c['default']['ready']),
  ('--enforce-eager skipped CUDA graphs and was ready sooner than the default', c['eager']['graphs'] == 0 and c['eager']['ready'] < c['default']['ready']),
  ('--enforce-eager decoded more slowly than with CUDA graphs', c['eager']['tpot'] > c['default']['tpot']),
  ('GPU utilisation was already high at 64 req/s, below the knee (>= 70%)', s['64']['gpu_util'] >= 70),
  ('GPU utilisation changed little across the knee (128 vs 64: within 20 points)', abs(s['128']['gpu_util'] - s['64']['gpu_util']) <= 20),
  ('waiting requests separated healthy from overloaded: none at 64, many at 128', s['64']['waiting_max'] <= 2 and s['128']['waiting'] >= 50),
  ('TTFT followed the waiting queue: at least 10x higher at 128 than at 64', s['128']['ttft_p50'] >= 10 * s['64']['ttft_p50']),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
