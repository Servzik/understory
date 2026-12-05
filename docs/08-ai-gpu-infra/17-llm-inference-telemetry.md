# H17 LLM inference telemetry

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [H15](15-inference-performance.md), [H16](16-inference-autoscaling.md),
[G1](../07-observability-sre/01-slis-slos-error-budgets.md) and [G2](../07-observability-sre/02-burn-rate-alerting.md) (SLOs,
burn rates), [G4](../07-observability-sre/04-promql.md) (PromQL and histograms).

**Progress**

- [ ] I can name the SLIs of a streaming LLM endpoint and where each is measured
- [ ] I can write a good SLO for a streaming endpoint and compute its compliance from histograms
- [ ] I can say which metric shows saturation, and which ones mislead
- [ ] I can avoid the histogram traps that make LLM latency dashboards lie

## Why this exists

An LLM response is a stream: a wait, a first token, then a token every few milliseconds. One latency number cannot
describe it, and end-to-end latency mostly measures how long the answer was. Interviewers ask:

- What is a good SLO for a streaming endpoint?
- Which metric tells you the server is saturated?

This chapter answers both from a measured setup: vLLM on the authoring machine's GPU (as in H14 to H16), scraped every
2 seconds by Prometheus, under normal load and overload. Lab: `labs/18-llm-telemetry/run-h17.sh`, runs 1 and 2 on
2026-12-05, 9/9 checks each.

## Mental model

```text
 request arrives ─ queue time ─┬─ prefill ─┬─ token ─ gap ─ token ─ gap ─ ... ─ last token
                               │           │       inter-token latency (ITL), time per output token
                               └── TTFT ───┘
 end-to-end = TTFT + (tokens − 1) × ITL        → depends on output length: a poor SLI by itself

 per request:  TTFT, ITL, queue time, prompt and output tokens, success
 per server:   waiting and running requests, KV-cache use, preemptions, token rates
```

## How it actually works

### The SLIs (documentation, measured)

| SLI | User experience | vLLM metric (type) |
|---|---|---|
| Time to first token | "Is it responding?" | `vllm:time_to_first_token_seconds` (histogram) |
| Inter-token latency | Streaming smoothness | `vllm:inter_token_latency_seconds` (histogram); `vllm:request_time_per_output_token_seconds` per request |
| Queue time | Waiting before any work | `vllm:request_queue_time_seconds` (histogram) |
| End-to-end latency | Total time; depends on length | `vllm:e2e_request_latency_seconds` (histogram) |
| Errors and successes | Availability | `vllm:request_success_total` (counter), plus HTTP status at the gateway |
| Throughput | Capacity used | `vllm:prompt_tokens_total`, `vllm:generation_tokens_total` (counters) |
| Saturation | Headroom | `vllm:num_requests_waiting`, `vllm:num_requests_running`, `vllm:kv_cache_usage_perc` (gauges), `vllm:num_preemptions_total` |

All carry `model_name` and `engine` labels (measured), so per-model SLOs come free. The bucket bounds matter, because
an SLO threshold should be a bucket bound. vLLM v0.34.0 exposed (measured):

- TTFT: 0.001, 0.005, 0.01, 0.02, 0.04, 0.06, 0.08, 0.1, 0.25, **0.5**, 0.75, 1.0, 2.5, 5, 7.5, 10 ... 2,560 s
- inter-token: 0.01, 0.025, **0.05**, 0.075, 0.1, 0.15 ... 80 s
- queue time: **0.3** (the smallest), 0.5, 0.8, 1.0, 1.5 ... 7,680 s

### Measured: normal load and overload

1,175-token prompts with 64 output tokens. Normal load was 32 requests per second for 60 s (about half the knee found
in H15); overload was 128 requests per second for 40 s. PromQL over each window, runs 1 and 2:

| | Normal (32 req/s) | Overload (128 req/s) |
|---|---|---|
| TTFT p50 / p95 (server histogram) | 27 / 39 ms | 16 to 19 / 37 to 38 s |
| TTFT p50 / p95 (client) | 32 to 34 / 53 to 54 ms | 17 to 19 / 33 to 37 s |
| Inter-token p50 / p95 | 5.1 to 5.2 / 9.7 to 9.8 ms | 75 to 78 / 98 ms |
| Mean queue time (sum ÷ count) | 0.0 ms | 15.9 to 18.3 s |
| Waiting requests, maximum | 0 | 2,312 to 2,470 |
| Running requests, average (the batch) | 11 to 12 | 227 to 230 |
| KV-cache use, maximum | 1.2 to 1.4% | 11.4 to 11.5% |
| Prompt / generated tokens per second | 34,000 / 1,850 | 70,700 to 75,200 / 3,900 to 4,100 |
| Share of requests with TTFT ≤ 0.5 s | 100% | 3.8 to 5.0% |
| Share of token gaps ≤ 0.05 s | 99.99 to 100% | 29.6 to 37.1% |

Overload shows up in TTFT first and hugely, since it is almost all queue time (the mean queue time is nearly the
median TTFT). Inter-token latency also degraded, 15 times at the median, because each decode step now served about
230 sequences instead of 12. KV-cache use stayed low because prompts were short relative to the cache. Saturation here
came from prefill capacity, not memory.

### A good SLO for a streaming endpoint

Write it about what users feel, per model, at a stated load, and as **good events ÷ all events** read from
histogram buckets rather than from percentiles:

- **Responsiveness:** 99% of requests receive their first token within 0.5 s.
- **Smoothness:** 99% of inter-token gaps are within 0.05 s (or a per-request bound on mean time per output token).
- **Availability:** 99.9% of requests succeed (no 5xx, not rejected for capacity).

Compliance is a bucket ratio, for example
`sum(increase(vllm:time_to_first_token_seconds_bucket{le="0.5"}[1h])) / sum(increase(vllm:time_to_first_token_seconds_count[1h]))`.
Measured: 100% at normal load, and 3.8 to 5.0% in overload. Against a 99% objective, overload burned the error budget
at about 95 times (TTFT) and 63 to 70 times (smoothness): the fast-burn page of G2 would fire within minutes. Do not
put an SLO on end-to-end latency for streaming: it grows with output length, so a model that writes longer answers
would look slower.

### Which metric shows saturation

**Waiting requests** (and the mean queue time behind them): zero at normal load, thousands in overload, measured both
here and in H16. Supporting signals: running requests at the engine's ceiling (about 230 here), KV-cache use near 100%
with preemptions for long-context traffic (H15), and the prompt-token rate at the replica's measured prefill
capacity. Not GPU utilisation, which reads near 100% at any load (H16).

### Histogram traps (measured)

- **Interpolation inside a wide bucket.** At normal load every request queued for 0 ms (mean 0.0 ms, 100% within
  0.3 s), yet `histogram_quantile` reported a queue-time p50 of 150 ms and a p95 of 285 ms. It interpolates linearly
  inside the first bucket, [0, 0.3 s]. In one run the server's TTFT p99 read 169 ms against the client's 63 ms, the
  same effect inside [0.1, 0.25 s]. Use bucket ratios for SLOs, sum ÷ count for means, and quantiles only where buckets
  are fine.
- **SLO thresholds must be bucket bounds.** 0.5 s (TTFT) and 0.05 s (inter-token) are; 0.3 s TTFT would not be.
- **`increase()` extrapolates.** Prometheus counted 1,916 and 1,922 requests against the client's 1,872 at normal load,
  and about 2.5% more in overload, partly because `increase()` extrapolates to the window's edges. Fine for ratios,
  imprecise for exact counts.
- **Server against client.** The client's TTFT included HTTP and tokenisation: 5 to 7 ms more at the median. The user
  sees the client view, so measure at the gateway too.

## Hands-on

```bash
bash labs/24-gpu/run-h14.sh                 # once: image and weights
bash labs/18-llm-telemetry/run-h17.sh       # NVIDIA GPU with 8 GB, Docker; about 5 minutes
```

Exercises:

1. Write the multi-window burn-rate alert (G2) for the TTFT SLO above, using the bucket ratio.
2. Change the TTFT objective to 0.3 s. What does the bucket list force you to do?
3. Add `--enable-prefix-caching` and send prompts that share 1,000 tokens. Which metrics show the effect?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Dashboard p50 queue time ~150 ms while users see no delay | Interpolation in a wide first bucket (measured) | Mean from sum ÷ count; bucket ratios |
| SLO looks met while users complain | SLO on end-to-end or on averages; no streaming SLIs | TTFT and inter-token SLOs as bucket ratios |
| SLO threshold not a bucket bound | Compliance query interpolates | Align objectives with buckets, or change buckets |
| Saturation noticed only from complaints | No alert on waiting requests or queue time | Alert on sustained waiting > 0 and on TTFT burn rate |
| Per-tenant problems invisible | Server metrics have no tenant label | Measure at the AI gateway per tenant |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Server histograms (vLLM) | Free, per model, engine view | Fixed buckets; no network or gateway time |
| Gateway or client metrics | User's view, per tenant | Extra instrumentation |
| Percentile panels | Familiar | Misleading with coarse buckets (measured) |
| Bucket-ratio SLOs | Exact against bucket bounds | Objectives limited to bucket bounds |
| Tracing per request | Root cause per slow request | Cost and sampling (G7) |

## Production and senior notes

- **Two latency SLOs for streaming:** first token and smoothness, both as bucket ratios, per model.
- **Alert on waiting requests and TTFT burn, not on GPU utilisation.**
- **Keep the gateway's view.** Tenants, auth failures, rate-limited and shed requests are invisible to the engine.
- **Version your SLOs with the model.** A new model or prompt template changes prefill cost and therefore TTFT.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "p99 latency is the SLO." | For streaming, end-to-end depends on output length; use TTFT and inter-token SLOs. |
| "Histogram quantiles are exact." | They interpolate: a p50 of 150 ms for a queue that was always empty (measured). |
| "The server's TTFT is the user's TTFT." | The client saw 5 to 7 ms more at the median (measured), and more across networks. |
| "KV-cache use shows saturation." | Here it stayed under 12% while the queue held over 2,000 requests (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> A streaming response has two latencies users feel: time to first token and the gap between tokens. End-to-end
> mostly measures answer length. I write SLOs as good events over total from the engine's histogram buckets: 99% of
> requests get a first token within half a second, and 99% of token gaps are within 50 milliseconds. I measured that
> with vLLM and Prometheus. At half the replica's capacity both were 100%. In overload only 4 to 5% of requests met
> the TTFT objective, a 95x burn rate, and TTFT was almost all queue time. The saturation signal is waiting requests:
> zero at normal load, over two thousand in overload. One trap: histogram quantiles interpolate inside buckets. vLLM's
> smallest queue bucket is 0.3 s, so a queue that was always empty showed a p50 of 150 ms. I use sum over count for
> means and bucket ratios for SLOs.

### Fundamental

**Q1. Name the SLIs of a streaming LLM endpoint.** Time to first token, inter-token latency (or time per output
token), success rate, and queue time as a leading indicator; throughput in tokens per second for capacity.

### Senior

**Q2. Which metric tells you the server is saturated?** Waiting requests and queue time. Also running requests at
the engine's limit, KV-cache use near full with preemptions for long contexts, and prompt tokens per second at the
measured prefill capacity. Not GPU utilisation.

**Q3. Why might a TTFT p99 panel disagree with users' experience?** Quantiles from coarse buckets interpolate, and
server TTFT excludes network and gateway time. Compare a bucket-ratio SLO and gateway-side measurements.

### Staff

**Q4. Define observability for a multi-tenant LLM platform.** Per model: TTFT and smoothness SLOs from engine
histograms, waiting and running gauges, KV-cache use, preemptions and token rates. Per tenant at the AI gateway:
request and token counts, errors, rate-limit rejections and client-side TTFT. Burn-rate alerts on the SLOs, saturation
alerts on waiting requests, traces for slow requests, and cost per million tokens per tenant (H8, H12).

## One-screen cheat sheet

| | |
|---|---|
| SLIs | TTFT, inter-token latency, success, queue time; tokens/s for capacity |
| vLLM | `time_to_first_token_seconds`, `inter_token_latency_seconds`, `request_queue_time_seconds`, `e2e_request_latency_seconds` (histograms); `num_requests_waiting/running`, `kv_cache_usage_perc` (gauges) |
| SLO | 99% TTFT ≤ 0.5 s; 99% gaps ≤ 0.05 s; as bucket ratios |
| Measured | normal: 100% / ~100%; overload: 4 to 5% / 30 to 37%; burn ~95x |
| Saturation | waiting requests (0 vs 2,300+), queue time; not GPU util |
| Traps | quantile interpolation (queue p50 150 ms for zero queue); thresholds must be bucket bounds; increase() extrapolates |

## Self-check

1. Why not put an SLO on end-to-end latency for a chat endpoint?
2. How do you compute the share of requests meeting "TTFT ≤ 0.5 s" from vLLM's metrics?
3. Why did the queue-time p50 read 150 ms at normal load?

<details markdown="1"><summary>Answers</summary>

1. It grows with the number of output tokens, which depends on the question, not on service health.
2. `increase` of the `le="0.5"` bucket over `increase` of the count, summed over series, over the SLO window.
3. Every observation fell in the first bucket, [0, 0.3 s], and `histogram_quantile` interpolates linearly inside it:
   the midpoint, 150 ms.

</details>

## Sources

- vLLM documentation: Metrics. <https://docs.vllm.ai/en/latest/usage/metrics.html>
- Prometheus documentation: histograms and summaries (`histogram_quantile`, interpolation); `increase()`.
  <https://prometheus.io/docs/practices/histograms/>, <https://prometheus.io/docs/prometheus/latest/querying/functions/>
- Handbook chapters G1 and G2 (SLOs, burn-rate alerting) and G4 (PromQL).
- Handbook lab: `labs/18-llm-telemetry/run-h17.sh` and `h17_promq.py` (with `labs/24-gpu/h15_bench.py`), runs 1 and 2
  on 2026-12-05 (vLLM v0.34.0, Prometheus v3.16.0 by digest).
