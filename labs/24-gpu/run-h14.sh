#!/usr/bin/env bash
# H14 lab: a real LLM serving engine on the lab GPU. vLLM's OpenAI-compatible server (image vllm/vllm-openai v0.34.0,
# by digest) serving Qwen/Qwen2.5-0.5B-Instruct (Apache-2.0, pinned to a Hugging Face revision).
#   1  Start the server; time until /health answers; what vLLM logs about memory, KV cache and CUDA graphs
#   2  h14_client.py: models, a chat completion, a streamed completion (TTFT, time per token), 1/8/32 concurrent
#      requests, and the names of the metrics on /metrics
#   3  GPU memory while serving; stop the server
# Needs: NVIDIA GPU with 8 GB, Docker with --gpus, internet the first time (about 10 GB of image, 1 GB of weights).
# The weights are cached in the Docker volume hf-cache. About 3 minutes after the first run.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
IMG=vllm/vllm-openai:v0.34.0@sha256:20fdb089454afbb324efa4110a2c025ff7b27cc1a086e07aa580b18df8ad1ce1
MODEL=Qwen/Qwen2.5-0.5B-Instruct
REV=7ae557604adf67be50417f59c2c2f167def9a775
PORT=18000
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h14-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
docker rm -f h14-vllm >/dev/null 2>&1 || true
t0=$(date +%s)
docker run -d --name h14-vllm --gpus all --ipc=host -p 127.0.0.1:$PORT:8000 -v hf-cache:/root/.cache/huggingface "$IMG" \
  --model "$MODEL" --revision "$REV" --max-model-len 4096 --gpu-memory-utilization 0.6 >/dev/null
for i in $(seq 1 900); do
  curl -sf "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && break
  docker ps --filter name=h14-vllm --format '{{.Status}}' | grep -q Up || { docker logs h14-vllm 2>&1 | tail -30; echo "UNEXPECTED: server exited"; exit 1; }
  sleep 1
done
echo "ready_s=$(( $(date +%s) - t0 ))" | tee "$OUT/facts.txt"
docker logs h14-vllm >"$OUT/server.log" 2>&1
{ grep -E "version|Loading weights took|Model loading took|GPU KV cache size|Maximum concurrency|Graph capturing finished|init engine|Available KV cache memory|torch.compile takes|memory profiling" "$OUT/server.log" || true; } | sed 's/^/  log | /' | cut -c1-260
"$PY" h14_client.py "http://127.0.0.1:$PORT" "$MODEL" "$OUT/client.json"
docker exec h14-vllm nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader | tee -a "$OUT/facts.txt"
docker logs h14-vllm 2>&1 | { grep -E "Avg prompt throughput|Avg generation throughput" || true; } | tail -3 | sed 's/^/  log | /' | cut -c1-260
docker rm -f h14-vllm >/dev/null
"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import json, re, sys
d = sys.argv[1]
c = json.load(open(d + '/client.json'))
log = open(d + '/server.log', encoding='utf-8', errors='replace').read()
load = {x['concurrency']: x for x in c['load']}
checks = [
  ('server came up and serves the model', c['models'] == ['Qwen/Qwen2.5-0.5B-Instruct']),
  ('chat completion answered (mentions Paris)', 'paris' in c['chat']['answer'].lower()),
  ('vLLM logged its KV cache capacity', re.search(r'GPU KV cache size', log) is not None),
  ('streaming: first token arrived before the rest', c['stream']['ttft_ms'] < c['stream']['total_s'] * 1000 / 2 and c['stream']['chunks'] >= 100),
  ('every request generated its 128 tokens', all(x['tokens'] == 128 * x['concurrency'] for x in c['load'])),
  ('batching: 32 concurrent requests reach at least 8x the tokens/s of one', load[32]['tokens_per_s'] >= 8 * load[1]['tokens_per_s']),
  ('the /metrics endpoint exposes vllm: metrics', len(c['metric_names']) >= 10),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
