"""H14: a small client for an OpenAI-compatible server (vLLM in the lab), standard library only.

  python h14_client.py URL MODEL OUT_JSON
Measures: /v1/models; one chat completion; one streamed completion (time to first token, time per output token);
throughput with 1, 8 and 32 concurrent requests that each generate 128 tokens; the metric names on /metrics.
"""
import json, statistics, sys, threading, time, urllib.request

URL, MODEL, OUT = sys.argv[1].rstrip('/'), sys.argv[2], sys.argv[3]

def post(path, body, stream=False):
    req = urllib.request.Request(URL + path, data=json.dumps(body).encode(), headers={'Content-Type': 'application/json'})
    return urllib.request.urlopen(req, timeout=300)

res = {}
res['models'] = [m['id'] for m in json.load(urllib.request.urlopen(URL + '/v1/models', timeout=30))['data']]

r = json.load(post('/v1/chat/completions', {'model': MODEL, 'messages': [{'role': 'user', 'content': 'Name the capital of France in one word.'}],
                                            'max_tokens': 16, 'temperature': 0}))
res['chat'] = {'answer': r['choices'][0]['message']['content'], 'usage': r['usage'], 'finish_reason': r['choices'][0]['finish_reason']}

def streamed(max_tokens=128):
    body = {'model': MODEL, 'prompt': 'Write a long story about a lighthouse keeper.', 'max_tokens': max_tokens,
            'temperature': 0, 'stream': True, 'ignore_eos': True}
    t0 = time.perf_counter(); first = None; times = []
    with post('/v1/completions', body) as resp:
        for line in resp:
            line = line.decode().strip()
            if not line.startswith('data: ') or line == 'data: [DONE]':
                continue
            chunk = json.loads(line[6:])
            if chunk['choices'] and chunk['choices'][0].get('text'):
                now = time.perf_counter()
                if first is None: first = now
                times.append(now)
    gaps = [(b - a) * 1000 for a, b in zip(times, times[1:])]
    return {'ttft_ms': round((first - t0) * 1000, 1), 'chunks': len(times), 'tpot_ms_median': round(statistics.median(gaps), 2),
            'total_s': round(times[-1] - t0, 3)}

streamed(16)  # warm-up
res['stream'] = streamed(128)

def load(n, max_tokens=128):
    lat = [None] * n; toks = [0] * n
    def one(i):
        body = {'model': MODEL, 'prompt': 'Request %d: write about the sea.' % i, 'max_tokens': max_tokens, 'temperature': 0, 'ignore_eos': True}
        s = time.perf_counter(); r = json.load(post('/v1/completions', body)); lat[i] = time.perf_counter() - s
        toks[i] = r['usage']['completion_tokens']
    t0 = time.perf_counter()
    th = [threading.Thread(target=one, args=(i,)) for i in range(n)]
    for t in th: t.start()
    for t in th: t.join()
    el = time.perf_counter() - t0
    return {'concurrency': n, 'tokens': sum(toks), 'seconds': round(el, 2), 'tokens_per_s': round(sum(toks) / el, 1),
            'latency_s_median': round(statistics.median(lat), 2), 'latency_s_max': round(max(lat), 2)}

res['load'] = [load(n) for n in (1, 8, 32)]
metrics = urllib.request.urlopen(URL + '/metrics', timeout=30).read().decode()
import re
names = sorted({re.sub(r'_(bucket|sum|count|created)$', '', l.split('{')[0].split(' ')[0]) for l in metrics.splitlines() if l.startswith('vllm:')})
res['metric_names'] = names
json.dump(res, open(OUT, 'w'), indent=1)
print(json.dumps({k: res[k] for k in ('models', 'chat', 'stream', 'load')}))
print('%d vllm: metric series names' % len(names))
