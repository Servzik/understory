# Interview bank: LLM and GPU observability

Entries for Part H's telemetry chapters: LLM inference telemetry (H17) and GPU and node signals (H18). Answer aloud
before opening each block. Tags use the format `track · level · topic`. Questions worked inside a chapter's
interview section are not repeated here.

Numbers marked measured come from the handbook's labs on one RTX 4070 Laptop GPU (vLLM v0.34.0, Prometheus v3.16.0
and DCGM Exporter 4.10.0). Use them for their ratios, not as benchmarks.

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

### LO-13 GPU utilisation is 100% but throughput is poor. Why?

`ML platform · senior · GPU efficiency`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing what the utilisation counter measures and how to find the real bottleneck.

**Strong spoken answer.** Utilisation is the share of time any kernel ran, not how much of the GPU it used. A kernel
on one SM of 36 read 95% in my lab and did about 1/46 of the work of the same kernel on all SMs. So I start from the
job's own throughput, then look for: kernels too small to fill the SMs, memory-bound kernels, fp32 instead of tensor
cores, power or thermal capping, and waiting on other GPUs. SM active, occupancy and tensor active confirm the first
three on data-centre GPUs; clock events confirm capping; per-rank step times confirm stragglers.

**Follow-up chain.**

1. *How do you raise SM use for inference?* Larger batches (continuous batching), fused kernels, CUDA graphs.
2. *For training?* Bigger micro-batches, bf16, fused optimisers, fewer host syncs.

**Weak answer and red flags.** "It's fine, the GPU is fully used."

**Chapter:** [H18](../08-ai-gpu-infra/18-gpu-node-signals-dcgm.md).

</details>

### LO-14 What does DCGM's SM active field measure, and how does it differ from GPU utilisation?

`ML platform · senior · DCGM`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The difference between time-based and space-based utilisation.

**Strong spoken answer.** GPU utilisation is time-based: was any kernel running during the sample. SM active is the
share of cycles each SM had at least one warp assigned, averaged across SMs, so it captures how much of the chip was
in use. SM occupancy goes further: how many warps were resident relative to the maximum. A one-SM kernel would show
near-100% utilisation and about 3% SM active on a 36-SM GPU (computed). These are DCGM profiling fields, available on
data-centre GPUs; on my GeForce GPU the exporter refused them.

**Follow-up chain.**

1. *And tensor active?* The share of cycles the tensor pipes were busy: near zero means no tensor cores in use.

**Weak answer and red flags.** "They're the same thing."

**Chapter:** [H18](../08-ai-gpu-infra/18-gpu-node-signals-dcgm.md).

</details>

### LO-15 Your GPUs don't expose profiling fields. How do you spot inefficient jobs?

`ML platform · senior · GPU efficiency`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Working with the signals you have.

**Strong spoken answer.** Power against the limit is the best cheap proxy: two kernels at the same utilisation drew 29
and 79 watts in my lab, in line with their work. Memory-controller utilisation flags memory-bound work. Clocks and
clock events show capping. Then the job's own throughput against a benchmark for that model and GPU. For a deeper look,
Nsight Systems on one job.

**Follow-up chain.**

1. *Could you rank teams by efficiency with this?* Roughly: power per allocated GPU-hour plus job throughput, not
   utilisation.

**Weak answer and red flags.** "Without DCGM profiling we can't tell."

**Chapter:** [H18](../08-ai-gpu-infra/18-gpu-node-signals-dcgm.md).

</details>

### LO-16 How do you detect GPU power or thermal throttling in Prometheus?

`SRE · fundamental · GPU health`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing the clock-event signals.

**Strong spoken answer.** Clock event reasons: DCGM Exporter's `DCGM_EXP_CLOCK_EVENTS_COUNT` by `clock_event`
(power_cap, sw_thermal, hw_thermal, hw_slowdown, hw_power_brake), plus SM clock against its usual value and power
against the enforced limit. In my lab a matmul had `power_cap` in every sample, drew the full 97 to 102 W limit and ran
the SM clock about 15% lower than lighter kernels. Power cap at full load is normal; hardware slowdown or power brake
points to cooling or power delivery.

**Follow-up chain.**

1. *The throttle-seconds counter barely moved. Why trust clock events?* The counter tracks time below application
   clocks, which may not apply; the event bits were the reliable signal here (measured).

**Weak answer and red flags.** Watching temperature alone.

**Chapter:** [H18](../08-ai-gpu-infra/18-gpu-node-signals-dcgm.md).

</details>

### LO-17 After a DCGM Exporter upgrade, GPU dashboards went blank. What happened?

`SRE · senior · operations`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Metric-name stability in exporters.

**Strong spoken answer.** Most likely renamed metrics. Recent exporters use DCGM's canonical names, such as
`DCGM_FI_DEV_GPU_UTIL_RATIO` as a 0-to-1 ratio, instead of `DCGM_FI_DEV_GPU_UTIL` in percent, and the 4.10.0 release
renamed the PCIe and NVLink byte fields too. I'd check `/metrics` against the dashboard queries, add recording rules
that map old names to new and fix the units, and read the release notes before the next upgrade. Other causes: a new
collector CSV, or the collection interval.

**Follow-up chain.**

1. *How do you prevent it?* Pin versions, test dashboards against the new exporter in staging, keep recording rules
   as the stable interface.

**Weak answer and red flags.** Restarting Prometheus.

**Chapter:** [H18](../08-ai-gpu-infra/18-gpu-node-signals-dcgm.md).

</details>

### LO-18 DCGM health shows WARN on a node at every load peak. Do you drain it?

`SRE · senior · GPU health`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Reading health severity and category.

**Strong spoken answer.** Not on WARN alone. I look at the watch, code and severity. In my lab the POWER watch reported
`DCGM_FR_CLOCK_THROTTLE_POWER` with severity MONITOR whenever the GPU hit its power cap: expected at full load. I'd
drain on FAIL, on ISOLATE or RESET severities, on Xids such as 79 or 48, on row-remap failure, or on repeated
hardware slowdown, then run diagnostics before returning the node.

**Follow-up chain.**

1. *What would make the power warning matter?* Caps far below the rated limit, or one GPU capping while its peers
   don't: a straggler in synchronous training.

**Weak answer and red flags.** Alerting and draining on any non-PASS.

**Chapter:** [H18](../08-ai-gpu-infra/18-gpu-node-signals-dcgm.md).

</details>

### LO-19 Why might a 10-second GPU stall not show on your dashboards?

`SRE · fundamental · sampling`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Sampling intervals at each layer.

**Strong spoken answer.** DCGM Exporter collects every 30 seconds by default, Prometheus scrapes on its own interval,
and the GPU's utilisation counter averages over its own sample period. A gauge read every 30 seconds can miss a
10-second gap entirely. For investigations I lower the collection interval (`-c 1000` in my lab) and use
framework-level step-time metrics, which see every step.

**Follow-up chain.**

1. *Cost of 1 s collection fleet-wide?* More DCGM overhead and many more samples; use it on demand or for a subset.

**Weak answer and red flags.** "Prometheus sees everything."

**Chapter:** [H18](../08-ai-gpu-infra/18-gpu-node-signals-dcgm.md).

</details>

### LO-20 Memory utilisation is 100% but framebuffer use is low. Contradiction?

`ML platform · fundamental · GPU memory`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Two meanings of "memory".

**Strong spoken answer.** No. Memory utilisation is the share of time the memory controller was reading or writing:
bandwidth activity. Framebuffer used is capacity. My lab's 1 GiB copy read 1.00 memory utilisation at 227 GB/s
while using a small part of 8 GB. A memory-bound kernel can saturate bandwidth with little capacity, and a loaded
model can fill capacity while idle.

**Follow-up chain.**

1. *Which matters for LLM decode?* Bandwidth: each token reads the weights and the KV cache (H15).

**Weak answer and red flags.** "It's out of memory."

**Chapter:** [H18](../08-ai-gpu-infra/18-gpu-node-signals-dcgm.md).

</details>

### LO-21 Which GPU signals would you put on every node's dashboard?

`SRE · senior · dashboards`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Covering saturation, efficiency, health and capacity.

**Strong spoken answer.** Utilisation next to power against the limit and SM clock; memory utilisation and
framebuffer used; clock events; temperature against the slowdown threshold; Xids, row remapping and PCIe replays;
health by watch and severity. On data-centre GPUs, SM active, occupancy, tensor and DRAM active. All labelled by node,
GPU UUID, pod and namespace, with the job's own throughput alongside.

**Follow-up chain.**

1. *What's missing for multi-GPU training?* NVLink and network throughput and errors, and per-rank step time.

**Weak answer and red flags.** Utilisation and temperature only.

**Chapter:** [H18](../08-ai-gpu-infra/18-gpu-node-signals-dcgm.md).

</details>

### LO-22 Utilisation dropped to 50% during training. What do you check?

`ML platform · senior · troubleshooting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Recognising host-side stalls.

**Strong spoken answer.** A drop means the GPU sat idle between kernels, so the cause is outside the GPU: the input
pipeline (data loader workers, storage throughput, decoding), host-side synchronisation or logging, checkpoint writes,
or waiting on a slower rank. My lab's stall pattern (0.1 s work, 0.1 s wait) read 0.50 and did 55% of the matmul's
work. I check CPU and I/O on the node, data loader timings, step-time breakdowns and whether the dip lines up with
checkpoints.

**Follow-up chain.**

1. *Launch-bound code?* Tiny kernels launched from Python read about 0.3 utilisation in my lab; CUDA graphs or
   larger fused ops fix it.

**Weak answer and red flags.** "Buy faster GPUs."

**Chapter:** [H18](../08-ai-gpu-infra/18-gpu-node-signals-dcgm.md).

</details>

### LO-23 How do you attribute GPU metrics to pods and teams?

`ML platform · senior · attribution`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Exporter pod mapping and its limits.

**Strong spoken answer.** DCGM Exporter maps GPUs to pods through the kubelet's pod-resources API and adds pod,
namespace and container labels; join them with namespace-to-team labels for chargeback (H12). The limits: with
time-slicing or MPS several pods share one GPU and the metrics are per GPU, not per process; MIG instances get their
own metrics. Allocation (who holds the GPU) and use (what they did with it) are separate reports.

**Follow-up chain.**

1. *Idle allocated GPUs?* Low utilisation and power on allocated GPUs over hours: report and reclaim.

**Weak answer and red flags.** "Use nvidia-smi on each node."

**Chapter:** [H18](../08-ai-gpu-infra/18-gpu-node-signals-dcgm.md).

</details>

### LO-24 For an LLM server, which is the better capacity signal: GPU metrics or engine metrics?

`ML platform · senior · signals`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Linking H17 and H18.

**Strong spoken answer.** Engine metrics. Waiting requests, queue time and TTFT showed overload directly in my lab,
while GPU utilisation read near 100% from light load upwards. GPU signals answer different questions: is the hardware
healthy, is it capped, and is the engine using it efficiently, which shows up in power and, on data-centre GPUs, SM
and tensor activity. I'd scale on engine metrics and alert on GPU health.

**Follow-up chain.**

1. *When does a GPU signal matter for capacity?* Framebuffer and KV-cache use for long contexts, and capping that
   lowers a replica's throughput.

**Weak answer and red flags.** "Scale when GPU utilisation passes 80%."

**Chapter:** [H18](../08-ai-gpu-infra/18-gpu-node-signals-dcgm.md).

</details>
