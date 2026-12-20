#!/usr/bin/env bash
# H15 lab: inference performance on the lab GPU with vLLM (as H14) serving Qwen2.5-0.5B-Instruct.
#   A  Default server (gpu-memory-utilization 0.6): KV-cache size reconciled with the model's config; time to first
#      token against request rate (about 1,000-token prompts, 64 output tokens, open-loop arrivals)
#   B  Small KV cache (gpu-memory-utilization 0.33, max-model-len 2048): 64 long requests at once; waiting and preemption
#   C  FP8 weights (--quantization fp8): weight memory, KV-cache tokens and throughput against BF16
#   D  Sizing larger models from their published configs (computed)
# Needs: as H14. About 7 minutes.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
IMG=vllm/vllm-openai:v0.34.0@sha256:20fdb089454afbb324efa4110a2c025ff7b27cc1a086e07aa580b18df8ad1ce1
MODEL=Qwen/Qwen2.5-0.5B-Instruct
REV=7ae557604adf67be50417f59c2c2f167def9a775
PORT=18000 U=http://127.0.0.1:18000
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h15-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
serve() { # serve <tag> <extra vllm args...>
  local tag=$1; shift
  docker rm -f h15-vllm >/dev/null 2>&1 || true
  docker run -d --name h15-vllm --gpus all --ipc=host -p 127.0.0.1:$PORT:8000 -v hf-cache:/root/.cache/huggingface "$IMG" \
    --model "$MODEL" --revision "$REV" "$@" >/dev/null
  for i in $(seq 1 600); do
    curl -sf "$U/health" >/dev/null 2>&1 && break
    docker ps --filter name=h15-vllm --format '{{.Status}}' | grep -q Up || { docker logs h15-vllm 2>&1 | tail -20; echo "UNEXPECTED: server exited"; exit 1; }
    sleep 1
  done
  docker logs h15-vllm >"$OUT/server-$tag.log" 2>&1
  { grep -E "Model loading took|Available KV cache memory|Graph capturing finished|GPU KV cache size|quantization" "$OUT/server-$tag.log" || true; } | sed "s/^/  $tag | /" | cut -c1-220
}

echo "== A: default server"
serve a --max-model-len 4096 --gpu-memory-utilization 0.6
for r in 8 64 128 256; do "$PY" h15_bench.py rate "$U" "$MODEL" $r 15 1000 64; done | tee "$OUT/a-rates.jsonl"
"$PY" h15_bench.py burst "$U" "$MODEL" 32 20 128 | tee "$OUT/a-burst.json"

echo "== B: small KV cache"
serve b --max-model-len 2048 --gpu-memory-utilization 0.33
"$PY" h15_bench.py burst "$U" "$MODEL" 64 700 1000 | tee "$OUT/b-burst.json"

echo "== C: FP8 weights"
serve c --max-model-len 4096 --gpu-memory-utilization 0.6 --quantization fp8
"$PY" h15_bench.py burst "$U" "$MODEL" 32 20 128 | tee "$OUT/c-burst.json"
curl -s "$U/v1/chat/completions" -H 'Content-Type: application/json' -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"Name the capital of France in one word.\"}],\"max_tokens\":8,\"temperature\":0}" >"$OUT/c-chat.json"
docker rm -f h15-vllm >/dev/null

"$PY" - "$OUT" <<'EOF' | tee "$OUT/summary.txt"
import json, re, sys
d = sys.argv[1]
def logv(tag, pat, conv=float):
    m = re.search(pat, open('%s/server-%s.log' % (d, tag), encoding='utf-8', errors='replace').read())
    return conv(m.group(1).replace(',', '')) if m else None
GiB = 2**30
# Qwen2.5-0.5B config: 24 layers, 2 KV heads, head_dim 896/14 = 64, BF16
kv_per_token = 2 * 24 * 2 * 64 * 2
avail = logv('a', r'Available KV cache memory: ([\d.]+) GiB'); graphs = logv('a', r'Graph capturing finished in \d+ secs, took ([\d.]+) GiB')
tokens = logv('a', r'GPU KV cache size: ([\d,]+) tokens', int)
print('A: config says %d bytes of KV cache per token; vLLM: %.2f GiB available, CUDA graphs then took %.2f GiB, cache = %d tokens' % (kv_per_token, avail, graphs, tokens))
print('   %d tokens x %d bytes = %.2f GiB; available minus graphs = %.2f GiB' % (tokens, kv_per_token, tokens * kv_per_token / GiB, avail - graphs))
for l in open(d + '/a-rates.jsonl'):
    r = json.loads(l)
    print('   rate %4.0f req/s: TTFT p50 %7.1f p99 %7.1f ms, queue %6.1f ms mean, %6.0f gen tokens/s, prompt %d tokens' % (
        r['rate'], r['ttft_ms']['p50'], r['ttft_ms']['p99'], r['queue_time_mean_ms'], r['gen_tokens_per_s'], r['prompt_tokens_median']))
a = json.load(open(d + '/a-burst.json')); b = json.load(open(d + '/b-burst.json')); c = json.load(open(d + '/c-burst.json'))
btok = logv('b', r'GPU KV cache size: ([\d,]+) tokens', int)
need = b['concurrency'] * (b['prompt_tokens_median'] + 1000)
print('B: KV cache %d tokens; 64 requests need about %d; preemptions %d; queue %.1f ms mean; TTFT p50 %.1f max %.1f ms; total p50 %.1f max %.1f ms' % (
    btok, need, b['preemptions'], b['queue_time_mean_ms'], b['ttft_ms']['p50'], b['ttft_ms']['max'], b['total_ms']['p50'], b['total_ms']['max']))
wa = logv('a', r'Model loading took ([\d.]+) GiB'); wc = logv('c', r'Model loading took ([\d.]+) GiB'); ctok = logv('c', r'GPU KV cache size: ([\d,]+) tokens', int)
chat = json.load(open(d + '/c-chat.json'))['choices'][0]['message']['content']
print('C: weights BF16 %.2f GiB, FP8 %.2f GiB; KV tokens %d vs %d; 32-request burst %.0f vs %.0f gen tokens/s; FP8 answer: %r' % (
    wa, wc, tokens, ctok, a['gen_tokens_per_s'], c['gen_tokens_per_s'], chat))
print('D: sizing from published configs (computed; BF16 weights and KV cache, activations and overheads excluded)')
for name, params, layers, kvh, hd in (('Qwen2.5-7B', 7615616512, 28, 4, 128), ('Qwen2.5-72B', 72706203648, 80, 8, 128)):
    kvt = 2 * layers * kvh * hd * 2
    for ctx, users in ((8192, 32), (32768, 16)):
        kv = kvt * ctx * users
        print('   %-12s weights %6.1f GiB; KV %3d KiB/token; %5d ctx x %2d users = %6.1f GiB KV; total %6.1f GiB -> %d x 80 GB GPU(s) at 90%% use' % (
            name, params * 2 / GiB, kvt // 1024, ctx, users, kv / GiB, (params * 2 + kv) / GiB, -(-(params * 2 + kv) // int(80e9 * 0.9))))
json.dump({'kv_per_token': kv_per_token, 'avail': avail, 'graphs': graphs, 'tokens': tokens, 'btok': btok, 'need': need,
           'wa': wa, 'wc': wc, 'ctok': ctok, 'chat': chat}, open(d + '/facts.json', 'w'))
EOF

"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import json, sys
d = sys.argv[1]
f = json.load(open(d + '/facts.json'))
rates = [json.loads(l) for l in open(d + '/a-rates.jsonl')]
a = json.load(open(d + '/a-burst.json')); b = json.load(open(d + '/b-burst.json')); c = json.load(open(d + '/c-burst.json'))
recon = f['tokens'] * f['kv_per_token'] / 2**30
checks = [
  ("vLLM's KV-cache token count matches the config's bytes per token and the memory left after CUDA graphs (within 3%)", abs(recon - (f['avail'] - f['graphs'])) / (f['avail'] - f['graphs']) < 0.03),
  ('prompts were about 1,000 tokens', 900 <= rates[0]['prompt_tokens_median'] <= 1400),
  ('time to first token rises with load: p99 at the highest rate at least 3x the lowest', rates[-1]['ttft_ms']['p99'] >= 3 * rates[0]['ttft_ms']['p99']),
  ('requests queued at the highest rate (mean queue time above that of the lowest)', rates[-1]['queue_time_mean_ms'] > rates[0]['queue_time_mean_ms']),
  ('small KV cache: the burst needed more KV than existed', f['need'] > f['btok']),
  ('small KV cache: vLLM preempted running requests to make KV space', b['preemptions'] > 0),
  ('FP8 weights take less memory than BF16 (at most 70%)', f['wc'] <= 0.7 * f['wa']),
  ('FP8 leaves room for more KV-cache tokens', f['ctok'] > f['tokens']),
  ('FP8 model still answers correctly (Paris)', 'paris' in f['chat'].lower()),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
