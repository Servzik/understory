# Interview bank: LLM and GPU observability

Entries for Part H's telemetry chapters: LLM inference telemetry (H17) and GPU and node signals (H18). Answer aloud
before opening each block. Tags use the format `track · level · topic`. Questions worked inside a chapter's
interview section are not repeated here.

Numbers marked measured come from the handbook's labs on one RTX 4070 Laptop GPU (vLLM v0.34.0 and Prometheus
v3.16.0). Use them for their ratios, not as benchmarks.

---

### LO-01 What is a good SLO for a streaming LLM endpoint?

`SRE · senior · SLOs`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Choosing SLIs that match how users experience a stream.

**Strong spoken answer.** Two latency objectives and one availability objective, per model. First, responsiveness:
99% of requests get a first token within half a second. Second, smoothness: 99% of gaps between tokens are within 50
milliseconds. Third, 99.9% of requests succeed. I compute them as good events over all events from the engine's
histogram buckets, not from percentiles. Measured with vLLM: at half a replica's capacity both latency objectives
were met by 100% of requests; in overload only 4 to 5% met the TTFT objective.

**Follow-up chain.**

1. *Why not end-to-end latency?* It grows with answer length, which reflects the question, not service health.
2. *Why 0.5 s and 0.05 s?* They are bucket bounds in vLLM's histograms, so compliance is exact.

**Weak answer and red flags.** "p99 latency under 2 seconds." One number for a stream.

**Chapter:** [H17](../08-ai-gpu-infra/17-llm-inference-telemetry.md).

</details>

### LO-02 Which metric tells you an LLM server is saturated?

`SRE · fundamental · saturation`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing the leading signal and rejecting the misleading one.

**Strong spoken answer.** Waiting requests, `vllm:num_requests_waiting`, and the queue time behind them. In my lab it
was zero at normal load and over 2,300 in overload, with a mean queue time of 16 to 18 seconds. Supporting signals
are running requests at the engine's ceiling, KV-cache use near full with preemptions for long-context traffic, and
the prompt-token rate at the replica's measured prefill capacity. Not GPU utilisation: it reads near 100% at any
load.

**Follow-up chain.**

1. *KV-cache use was low in overload. Why?* Prompts were short relative to the cache; prefill compute, not memory, was
   the limit. With long contexts KV fills first.

**Weak answer and red flags.** "GPU utilisation above 90%."

**Chapter:** [H17](../08-ai-gpu-infra/17-llm-inference-telemetry.md).

</details>

### LO-03 Your dashboard shows a queue-time p50 of 150 ms, but users see no delay. Explain.

`SRE · senior · histograms`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Understanding how `histogram_quantile` works.

**Strong spoken answer.** Prometheus histograms keep counts per bucket, and `histogram_quantile` interpolates
linearly inside the bucket where the quantile falls. vLLM's smallest queue-time bucket is 0.3 seconds. If every
request queued for zero seconds, all observations sit in [0, 0.3], and the median comes out as the midpoint, 150 ms.
I measured exactly that: p50 150 ms, p95 285 ms, mean 0.0 ms. The fix is sum over count for the mean, and the ratio of
the 0.3 bucket to the count for "queued under 0.3 s".

**Follow-up chain.**

1. *How would you get finer resolution?* Native histograms, or an engine change to the bucket list.

**Weak answer and red flags.** "The queue is 150 ms; add capacity."

**Chapter:** [H17](../08-ai-gpu-infra/17-llm-inference-telemetry.md).

</details>

### LO-04 Write the PromQL for TTFT SLO compliance over the last hour.

`SRE · senior · PromQL`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Bucket-ratio SLIs in PromQL.

**Strong spoken answer.** The increase of the bucket at the objective divided by the increase of the count, each
summed across replicas:
`sum(increase(vllm:time_to_first_token_seconds_bucket{le="0.5"}[1h])) / sum(increase(vllm:time_to_first_token_seconds_count[1h]))`.
Add `by (model_name)` on both sides for per-model SLOs. One minus that is the error rate; divided by one minus the
objective it is the burn rate.

**Follow-up chain.**

1. *What if the objective is 0.3 s?* There is no 0.3 bucket for TTFT, so the query would need interpolation. Pick a
   bucket bound or change the buckets.
2. *Why `increase` rather than raw counters?* Counters reset on restart; `increase` handles resets.

**Weak answer and red flags.** `histogram_quantile(0.99, ...) < 0.5` as an SLI.

**Chapter:** [H17](../08-ai-gpu-infra/17-llm-inference-telemetry.md).

</details>

### LO-05 Why do server-side and client-side TTFT differ?

`SRE · fundamental · measurement`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing where each measurement starts and stops.

**Strong spoken answer.** The engine measures from when it received the request to when it produced the first token.
The client adds HTTP, the API server's tokenisation and detokenisation, the gateway and the network. On one machine
I measured 5 to 7 ms more at the median on the client. Across regions or through an AI gateway it is much more. The
user feels the client view, so I measure TTFT at the gateway too.

**Follow-up chain.**

1. *The server p99 was higher than the client's in one run. How?* Interpolation inside the [0.1, 0.25 s] bucket: 169
   ms against the client's 63 ms.

**Weak answer and red flags.** "They should be identical."

**Chapter:** [H17](../08-ai-gpu-infra/17-llm-inference-telemetry.md).

</details>

### LO-06 TTFT has risen tenfold. How do you find out why?

`SRE · senior · troubleshooting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Decomposing TTFT.

**Strong spoken answer.** TTFT is queue time plus prefill. I check the mean queue time and waiting requests first: if
they rose, it is capacity, arrival rate or a lost replica. In my overload test the mean queue time was nearly the
whole TTFT. If the queue is empty, prefill got slower: longer prompts (prompt tokens per request), a changed template
or system prompt, lost prefix-cache hits, or a slower GPU or new model version. Then per model and per replica to see
whether it is one bad replica.

**Follow-up chain.**

1. *Which vLLM metric separates prefill time?* `vllm:request_prefill_time_seconds`, alongside queue time.

**Weak answer and red flags.** Restarting pods before looking.

**Chapter:** [H17](../08-ai-gpu-infra/17-llm-inference-telemetry.md).

</details>

### LO-07 Why did inter-token latency degrade in overload, not only TTFT?

`ML platform · senior · batching`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Linking continuous batching to decode speed.

**Strong spoken answer.** With continuous batching every decode step serves all running sequences, and prefill work
for new requests is mixed into the same steps. In overload the batch grew from about 12 to about 230 sequences, so
each step took longer and the median gap rose from 5 ms to 75 to 78 ms (measured). Queueing protects running
requests only up to the engine's batch limits; to protect smoothness you cap concurrent sequences or batched tokens
and shed load.

**Follow-up chain.**

1. *Which settings?* `--max-num-seqs` and `--max-num-batched-tokens`; trade throughput for latency.

**Weak answer and red flags.** "Decode speed is fixed by the GPU."

**Chapter:** [H17](../08-ai-gpu-infra/17-llm-inference-telemetry.md).

</details>

### LO-08 How do you alert on an LLM endpoint's SLO?

`SRE · senior · alerting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Applying burn-rate alerting to token SLIs.

**Strong spoken answer.** Multi-window burn-rate alerts on each SLO's bucket ratio: page when the 1-hour and 5-minute
burn rates both exceed about 14, ticket on slower burns over 6 hours and 3 days. In overload I measured burn rates of
95 against the TTFT SLO and 63 to 70 against smoothness, so the page would fire within minutes. Plus a saturation
alert on sustained waiting requests, which often fires before the SLO burns.

**Follow-up chain.**

1. *Low traffic models?* Burn rates are noisy with few requests; use longer windows or a minimum request count.

**Weak answer and red flags.** Alerting on a static p99 threshold.

**Chapter:** [H17](../08-ai-gpu-infra/17-llm-inference-telemetry.md).

</details>

### LO-09 What can the inference engine's metrics not tell you?

`ML platform · staff · platform observability`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing the gateway's role.

**Strong spoken answer.** The engine has no tenant, API key or route; it does not see requests rejected by auth, rate
limits or load shedding before they reach it, nor network or gateway time. So per-tenant usage, cost, quota
rejections and client-perceived TTFT come from the AI gateway. Content quality, safety and hallucination need
evaluation and tracing pipelines, not latency metrics.

**Follow-up chain.**

1. *Where does cost per tenant come from?* Gateway token counts per tenant multiplied by cost per million tokens.

**Weak answer and red flags.** "vLLM metrics cover everything."

**Chapter:** [H17](../08-ai-gpu-infra/17-llm-inference-telemetry.md).

</details>

### LO-10 Prometheus says 1,922 requests; the client sent 1,872. Which is wrong?

`SRE · senior · PromQL`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** How `increase()` and `rate()` extrapolate.

**Strong spoken answer.** Neither is exactly wrong. `increase()` extrapolates the counter's change to the edges of the
window when samples don't line up with it, so counts over short windows can be a few per cent off; I measured about
2.4 to 2.7%. For SLO ratios both numerator and denominator are extrapolated the same way, so the ratio holds. For
billing or exact counts, use the raw counters at known times or logs.

**Follow-up chain.**

1. *Would a longer window help?* Yes: the edge error stays roughly constant while the total grows.

**Weak answer and red flags.** "Prometheus drops samples."

**Chapter:** [H17](../08-ai-gpu-infra/17-llm-inference-telemetry.md).

</details>

### LO-11 How would you set up per-model SLOs on a shared vLLM fleet?

`ML platform · senior · SLOs`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Using labels and owning objectives per model.

**Strong spoken answer.** vLLM labels its metrics with `model_name`, so I group the bucket ratios by model. Each model
gets objectives that suit it: a small chat model might have 0.5 s TTFT, a large reasoning model 2.5 s. Objectives
are versioned with the model and template, since prefill cost changes with them. Dashboards show each model's TTFT
and smoothness compliance, waiting requests and token rates side by side.

**Follow-up chain.**

1. *LoRA adapters on one base model?* Label by adapter at the gateway, or use engine labels where available.

**Weak answer and red flags.** One fleet-wide latency SLO.

**Chapter:** [H17](../08-ai-gpu-infra/17-llm-inference-telemetry.md).

</details>

### LO-12 What would you put on an LLM serving dashboard's first row?

`SRE · fundamental · dashboards`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Prioritising user-facing signals.

**Strong spoken answer.** SLO compliance and burn rate for TTFT and smoothness, request and error rate, waiting
requests and mean queue time. Second row: running requests, KV-cache use, preemptions, prompt and generated tokens per
second. Third row: per-replica breakdowns and GPU signals. Percentile panels only where the buckets are fine enough.

**Follow-up chain.**

1. *Where does GPU utilisation go?* Low down, for hardware health, not for capacity.

**Weak answer and red flags.** GPU utilisation and memory as the top panels.

**Chapter:** [H17](../08-ai-gpu-infra/17-llm-inference-telemetry.md).

</details>
