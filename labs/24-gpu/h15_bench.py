"""H15: load generators for an OpenAI-compatible server (vLLM in the lab), standard library only.

  python h15_bench.py rate URL MODEL RATE SECONDS PROMPT_WORDS MAX_TOKENS
      Open-loop Poisson arrivals at RATE requests per second for SECONDS, each a streamed completion of a prompt of
      about PROMPT_WORDS words; reports time-to-first-token and total-time percentiles, tokens per second, and the
      server's queue-time and preemption counters over the run.
  python h15_bench.py burst URL MODEL N PROMPT_WORDS MAX_TOKENS
      N requests at once; same report.
Prints one JSON object.
"""
import json, random, re, statistics, sys, threading, time, urllib.request

def scrape(url):
    txt = urllib.request.urlopen(url + '/metrics', timeout=30).read().decode()
    def val(name):
        tot = 0.0
        for l in txt.splitlines():
            if l.startswith(name + '{') or l.startswith(name + ' '):
                tot += float(l.rsplit(' ', 1)[1])
        return tot
    return {k: val(k) for k in ('vllm:request_queue_time_seconds_sum', 'vllm:request_queue_time_seconds_count',
                                'vllm:num_preemptions_total', 'vllm:prompt_tokens_total', 'vllm:generation_tokens_total')}

def one(url, model, words, max_tokens, seed, out, idx):
    prompt = ' '.join(['The lighthouse keeper counted the ships in the harbour every night.'] * max(1, words // 11)) + ' Request %d.' % seed
    body = {'model': model, 'prompt': prompt, 'max_tokens': max_tokens, 'temperature': 0, 'stream': True,
            'ignore_eos': True, 'stream_options': {'include_usage': True}}
    req = urllib.request.Request(url + '/v1/completions', data=json.dumps(body).encode(), headers={'Content-Type': 'application/json'})
    t0 = time.perf_counter(); first = None; usage = None
    with urllib.request.urlopen(req, timeout=600) as r:
        for line in r:
            line = line.decode().strip()
            if not line.startswith('data: ') or line == 'data: [DONE]':
                continue
            c = json.loads(line[6:])
            if c.get('usage'): usage = c['usage']
            if c.get('choices') and c['choices'][0].get('text') and first is None:
                first = time.perf_counter()
    out[idx] = {'ttft': first - t0, 'total': time.perf_counter() - t0, 'prompt_tokens': usage['prompt_tokens'], 'completion_tokens': usage['completion_tokens']}

def report(url, threads, out, t_start, before):
    for t in threads: t.join()
    el = time.perf_counter() - t_start
    after = scrape(url)
    d = {k: after[k] - before[k] for k in before}
    ok = [o for o in out if o]
    q = lambda xs, p: round(sorted(xs)[min(len(xs) - 1, int(p * len(xs)))] * 1000, 1)
    ttft = [o['ttft'] for o in ok]; tot = [o['total'] for o in ok]
    return {'requests': len(ok), 'prompt_tokens_median': statistics.median(o['prompt_tokens'] for o in ok),
            'ttft_ms': {'p50': q(ttft, .5), 'p95': q(ttft, .95), 'p99': q(ttft, .99), 'max': round(max(ttft) * 1000, 1)},
            'total_ms': {'p50': q(tot, .5), 'p99': q(tot, .99), 'max': round(max(tot) * 1000, 1)},
            'gen_tokens_per_s': round(sum(o['completion_tokens'] for o in ok) / el, 1),
            'queue_time_mean_ms': round(1000 * d['vllm:request_queue_time_seconds_sum'] / max(1, d['vllm:request_queue_time_seconds_count']), 1),
            'preemptions': int(d['vllm:num_preemptions_total']), 'seconds': round(el, 1)}

if __name__ == '__main__':
    mode, url, model = sys.argv[1], sys.argv[2].rstrip('/'), sys.argv[3]
    if mode == 'rate':
        rate, secs, words, mt = float(sys.argv[4]), float(sys.argv[5]), int(sys.argv[6]), int(sys.argv[7])
        rng = random.Random(42); arrivals = []; t = 0.0
        while t < secs:
            t += rng.expovariate(rate); arrivals.append(t)
        out = [None] * len(arrivals); threads = []
        before = scrape(url); t0 = time.perf_counter()
        for i, a in enumerate(arrivals):
            d = t0 + a - time.perf_counter()
            if d > 0: time.sleep(d)
            th = threading.Thread(target=one, args=(url, model, words, mt, i, out, i)); th.start(); threads.append(th)
        r = report(url, threads, out, t0, before); r['rate'] = rate
    else:
        n, words, mt = int(sys.argv[4]), int(sys.argv[5]), int(sys.argv[6])
        out = [None] * n
        before = scrape(url); t0 = time.perf_counter()
        threads = [threading.Thread(target=one, args=(url, model, words, mt, i, out, i)) for i in range(n)]
        for th in threads: th.start()
        r = report(url, threads, out, t0, before); r['concurrency'] = n
    print(json.dumps(r), flush=True)
