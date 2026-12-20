#!/usr/bin/env bash
# H17 lab: LLM inference telemetry from the server's own metrics, with Prometheus.
# vLLM v0.34.0 serving Qwen2.5-0.5B-Instruct on the lab GPU (as H14 to H16), scraped every 2 s by Prometheus v3.16.0.
#
#   1  The histogram buckets vLLM exposes for TTFT and inter-token latency (the SLO bounds must be bucket bounds)
#   2  Normal load (32 requests/s for 60 s) and overload (128 requests/s for 40 s), 1,175-token prompts, 64 output
#      tokens; for each window, PromQL: TTFT, inter-token, queue and end-to-end percentiles; token rates; running and
#      waiting requests; KV-cache use; and SLO compliance for "TTFT <= 0.5 s" and "inter-token latency <= 0.05 s"
#   3  The client's own TTFT for the same requests, against the server's
#
# Needs: NVIDIA GPU with 8 GB, Docker with --gpus, the H14 image and weights. About 5 minutes.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
IMG=vllm/vllm-openai:v0.34.0@sha256:20fdb089454afbb324efa4110a2c025ff7b27cc1a086e07aa580b18df8ad1ce1
PROMIMG=prom/prometheus:v3.16.0@sha256:e04987641b57704f408e31f6373ba4138ecf27cb4a165d24aabb6c38fddd0f06
MODEL=Qwen/Qwen2.5-0.5B-Instruct
REV=7ae557604adf67be50417f59c2c2f167def9a775
U=http://127.0.0.1:18000 P=http://127.0.0.1:19090 NET=h17-net
SLO_TTFT=0.5 SLO_ITL=0.05
BENCH=../24-gpu/h15_bench.py
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h17-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
cleanup() { docker rm -f h17-vllm h17-prom >/dev/null 2>&1 || true; docker network rm $NET >/dev/null 2>&1 || true; }
cleanup; trap cleanup EXIT
docker network create $NET >/dev/null
docker run -d --name h17-vllm --network $NET --gpus all --ipc=host -p 127.0.0.1:18000:8000 -v hf-cache:/root/.cache/huggingface "$IMG" \
  --model "$MODEL" --revision "$REV" --max-model-len 4096 --gpu-memory-utilization 0.6 >/dev/null
cat >"$OUT/prometheus.yml" <<EOF
global: {scrape_interval: 2s, evaluation_interval: 2s}
scrape_configs:
  - job_name: vllm
    static_configs: [{targets: ["h17-vllm:8000"]}]
EOF
W=$(cygpath -w "$HERE/$OUT" 2>/dev/null || echo "$HERE/$OUT")
docker run -d --name h17-prom --network $NET -p 127.0.0.1:19090:9090 -v "$W/prometheus.yml:/etc/prometheus/prometheus.yml:ro" "$PROMIMG" >/dev/null
for i in $(seq 1 600); do curl -sf "$U/health" >/dev/null 2>&1 && break; sleep 1; done
curl -sf "$U/health" >/dev/null || { docker logs h17-vllm 2>&1 | tail -20; echo "UNEXPECTED: vLLM not ready"; exit 1; }
for i in $(seq 1 60); do curl -s "$P/api/v1/targets" | grep -q '"health":"up"' && break; sleep 1; done
echo "== 1: histogram buckets"
curl -s "$U/metrics" | grep -E '^vllm:(time_to_first_token_seconds|inter_token_latency_seconds)_bucket' | sed -E 's/.*(vllm:[a-z_]+)_bucket\{.*le="([^"]+)".*/\1 \2/' | awk '{b[$1]=b[$1]" "$2} END {for (k in b) print k":"b[k]}' | tee "$OUT/buckets.txt"
"$PY" "$BENCH" burst "$U" "$MODEL" 8 20 16 >/dev/null   # warm-up, not counted
sleep 10
phase() { # phase <name> <rate> <seconds>
  local t0; t0=$(date +%s)
  "$PY" "$BENCH" rate "$U" "$MODEL" $2 $3 1000 64 >"$OUT/client-$1.json"
  sleep 5   # one more scrape after the last request
  local t1; t1=$(date +%s)
  echo "== 2: $1 ($2 req/s for $3 s)"
  "$PY" h17_promq.py "$P" $(( t1 - t0 )) $t1 "$OUT/prom-$1.json" $SLO_TTFT $SLO_ITL >/dev/null
  sleep 15  # let the queue drain before the next window
}
phase normal 32 60
phase overload 128 40

"$PY" - "$OUT" <<'EOF' | tee "$OUT/summary.txt"
import json, sys
d = sys.argv[1]
ms = lambda v: '%7.1f' % (v * 1000) if v is not None else '    n/a'
for ph in ('normal', 'overload'):
    p = json.load(open('%s/prom-%s.json' % (d, ph))); c = json.load(open('%s/client-%s.json' % (d, ph)))
    t, i, qd, e = (p[k] for k in ('time_to_first_token_seconds', 'inter_token_latency_seconds', 'request_queue_time_seconds', 'e2e_request_latency_seconds'))
    print('%s: %d requests in the window; client counted %d' % (ph, p['requests'] or 0, c['requests']))
    print('  server TTFT    p50 %s p95 %s p99 %s ms   (client p50 %.1f p95 %.1f p99 %.1f ms)' % (ms(t['0.5']), ms(t['0.95']), ms(t['0.99']), c['ttft_ms']['p50'], c['ttft_ms']['p95'], c['ttft_ms']['p99']))
    print('  inter-token    p50 %s p95 %s p99 %s ms' % (ms(i['0.5']), ms(i['0.95']), ms(i['0.99'])))
    print('  queue time     p50 %s p95 %s p99 %s ms (interpolated; smallest bucket 0.3 s); mean %s ms; %.4f queued <= 0.3 s' % (ms(qd['0.5']), ms(qd['0.95']), ms(qd['0.99']), ms(p['queue_mean_s']), p['queued_le_0_3_ratio']))
    print('  end-to-end     p50 %s p95 %s p99 %s ms' % (ms(e['0.5']), ms(e['0.95']), ms(e['0.99'])))
    print('  tokens/s: prompt %.0f, generated %.0f; running avg %.1f; waiting max %.0f; KV max %.1f%%; preemptions %.0f' % (
        p['prompt_tokens_per_s'], p['generation_tokens_per_s'], p['running_avg'], p['waiting_max'], 100 * p['kv_usage_max'], p['preemptions'] or 0))
    s = p['slo']
    for name, key, target in (('TTFT <= %ss' % s['ttft_le'], 'ttft_good_ratio', 0.99), ('ITL <= %ss' % s['itl_le'], 'itl_good_ratio', 0.99)):
        g = s[key]
        print('  SLO %-14s good %.4f; against a 99%% objective the error budget burns at %.1fx' % (name, g, (1 - g) / (1 - target)))
EOF

"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import json, sys
d = sys.argv[1]
b = open(d + '/buckets.txt').read()
n, o = (json.load(open('%s/prom-%s.json' % (d, ph))) for ph in ('normal', 'overload'))
cn, co = (json.load(open('%s/client-%s.json' % (d, ph))) for ph in ('normal', 'overload'))
checks = [
  ('vLLM exposes TTFT and inter-token histograms with 0.5 s and 0.05 s bucket bounds', 'time_to_first_token_seconds' in b and ' 0.5' in b and 'inter_token_latency_seconds' in b and ' 0.05' in b),
  ('Prometheus counted the requests of each window (within 10% of the client)', abs(n['requests'] - cn['requests']) <= 0.1 * cn['requests'] and abs(o['requests'] - co['requests']) <= 0.1 * co['requests']),
  ("server-side TTFT median within 2x of the client's (normal load)", 0.5 <= n['time_to_first_token_seconds']['0.5'] * 1000 / cn['ttft_ms']['p50'] <= 2.0),
  ('normal load meets the TTFT objective for at least 99% of requests', n['slo']['ttft_good_ratio'] >= 0.99),
  ('overload misses it: under 50% of requests within 0.5 s', o['slo']['ttft_good_ratio'] < 0.5),
  ('saturation shows as waiting requests: none at normal load, many in overload', n['waiting_max'] == 0 and o['waiting_max'] >= 50),
  ('queue time from sum/count: mean under 0.05 s at normal load, over 1 s in overload', n['queue_mean_s'] < 0.05 and o['queue_mean_s'] > 1),
  ('bucket resolution: at normal load at least 99% queued <= 0.3 s, yet the interpolated queue p50 reads >= 0.1 s', n['queued_le_0_3_ratio'] >= 0.99 and n['request_queue_time_seconds']['0.5'] >= 0.1),
  ('more sequences in each batch in overload (running average higher)', o['running_avg'] > n['running_avg']),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
