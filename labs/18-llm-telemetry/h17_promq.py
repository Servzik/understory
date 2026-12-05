"""H17: read an LLM server's Prometheus metrics for one time window, standard library only.

  python h17_promq.py PROM_URL WINDOW_SECONDS END_UNIX OUT_JSON SLO_TTFT_S SLO_ITL_S
Runs PromQL instant queries at END_UNIX over the last WINDOW_SECONDS: TTFT, inter-token latency, queue time and
end-to-end latency percentiles from vLLM's histograms; token rates; running and waiting requests; KV-cache use; and
the share of requests meeting a TTFT and an inter-token-latency objective (from the histogram bucket at that bound).
"""
import json, sys, urllib.parse, urllib.request

prom, w, end, out, slo_ttft, slo_itl = sys.argv[1], int(sys.argv[2]), float(sys.argv[3]), sys.argv[4], sys.argv[5], sys.argv[6]

def q(expr):
    url = prom + '/api/v1/query?' + urllib.parse.urlencode({'query': expr, 'time': end})
    r = json.load(urllib.request.urlopen(url, timeout=30))
    res = r['data']['result']
    return float(res[0]['value'][1]) if res else None

W = '%ds' % w
hist = lambda name, p: 'histogram_quantile(%s, sum by (le) (increase(vllm:%s_bucket[%s])))' % (p, name, W)
good = lambda name, le: 'sum(increase(vllm:%s_bucket{le="%s"}[%s])) / sum(increase(vllm:%s_count[%s]))' % (name, le, W, name, W)
r = {'window_s': w}
for name in ('time_to_first_token_seconds', 'inter_token_latency_seconds', 'request_queue_time_seconds', 'e2e_request_latency_seconds'):
    r[name] = {p: q(hist(name, p)) for p in ('0.5', '0.95', '0.99')}
r['requests'] = q('sum(increase(vllm:request_success_total[%s]))' % W)
r['generation_tokens_per_s'] = q('sum(rate(vllm:generation_tokens_total[%s]))' % W)
r['prompt_tokens_per_s'] = q('sum(rate(vllm:prompt_tokens_total[%s]))' % W)
r['running_avg'] = q('avg_over_time(sum(vllm:num_requests_running)[%s:2s])' % W)
r['waiting_max'] = q('max_over_time(sum(vllm:num_requests_waiting)[%s:2s])' % W)
r['kv_usage_max'] = q('max_over_time(max(vllm:kv_cache_usage_perc)[%s:2s])' % W)
r['preemptions'] = q('sum(increase(vllm:num_preemptions_total[%s]))' % W)
r['queue_mean_s'] = q('sum(increase(vllm:request_queue_time_seconds_sum[%s])) / sum(increase(vllm:request_queue_time_seconds_count[%s]))' % (W, W))
r['queued_le_0_3_ratio'] = q(good('request_queue_time_seconds', '0.3'))
r['slo'] = {'ttft_le': slo_ttft, 'itl_le': slo_itl,
            'ttft_good_ratio': q(good('time_to_first_token_seconds', slo_ttft)),
            'itl_good_ratio': q(good('inter_token_latency_seconds', slo_itl))}
json.dump(r, open(out, 'w'), indent=1)
print(json.dumps(r))
