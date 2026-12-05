# H15 Inference performance: batching, KV cache, quantisation, sizing

**Reading time:** 35 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [H1](01-gpu-fundamentals.md) (the roofline), [H14](14-model-serving-stacks.md) (vLLM).

**Progress**

- [ ] I can compute the GPU memory a model needs at a given context length and concurrency
- [ ] I can explain prefill against decode, and why time to first token rises under load
- [ ] I can explain what happens when the KV cache runs out
- [ ] I can weigh quantisation by memory, speed and quality

## Why this exists

Inference sizing is the most common quantitative question in AI-infra interviews:

- How much GPU memory does this model need at this context length and concurrency?
- Why does time to first token rise under load?

Both follow from two facts. Generating a token reads the whole model once (H1). Every token in flight holds keys and
values for every layer in the KV cache. This chapter turns those facts into formulas and checks them against vLLM on
the authoring machine's GPU (Qwen2.5-0.5B-Instruct, as in H14): KV-cache size against the model's configuration, time
to first token against request rate, a KV cache that runs out, and FP8 weights. Lab: `labs/24-gpu/run-h15.sh`, runs
1 and 2 on 2026-12-05.

## Mental model

```text
 request ──► queue ──► prefill: whole prompt at once (compute-bound) ──► first token (TTFT)
                                                                            │
                         decode: one token per step for every running sequence (memory-bound)
                         each step reads all weights once, shared by the batch  ──► next tokens (time per token)

 GPU memory = weights + KV cache + activations and CUDA graphs
 KV cache per token = 2 (K and V) × layers × KV heads × head dim × bytes per value
 KV cache needed    = tokens in flight (prompt + output, per sequence) × concurrency × KV per token
```

## How it actually works

### The KV cache, computed and measured

Attention needs every earlier token's keys and values, so the engine stores them per layer. For Qwen2.5-0.5B
(published config: 24 layers, 2 KV heads, head dimension 896 ÷ 14 = 64, BF16):

2 × 24 × 2 × 64 × 2 bytes = **12,288 bytes per token**.

vLLM reported (runs 1 and 2, at `--gpu-memory-utilization 0.6` on the 8 GB card): 3.14 GiB available for the KV
cache, then 0.39 GiB taken by CUDA graph capture, then a cache of **237,568 tokens**. 237,568 × 12,288 bytes =
2.72 GiB, against 3.14 − 0.39 = 2.75 GiB left after the graphs. The formula predicts the engine's own number to
about 1%; the rest is rounding to whole cache blocks (inferred). Its log line "maximum concurrency for 4,096 tokens
per request: 58.00x" is the same number divided by the context length.

Models use grouped-query attention (few KV heads) precisely to shrink this. With 14 query heads but only 2 KV heads,
Qwen2.5-0.5B's cache is 7 times smaller than one KV head per query head would make it.

### Sizing larger models (computed)

From the published configs (BF16 weights and cache; activations and engine overheads excluded, so treat the totals as
floors):

| Model | Weights | KV per token | 8,192 context × 32 users | 32,768 context × 16 users |
|---|---|---|---|---|
| Qwen2.5-7B (28 layers, 4 KV heads, head dim 128) | 14.2 GiB | 56 KiB | KV 14.0 GiB → total 28.2 GiB: one 80 GB GPU | KV 28.0 GiB → 42.2 GiB: one 80 GB GPU |
| Qwen2.5-72B (80 layers, 8 KV heads, head dim 128) | 135.4 GiB | 320 KiB | KV 80 GiB → 215.4 GiB: four 80 GB GPUs | KV 160 GiB → 295.4 GiB: five 80 GB GPUs |

GPU counts assume 90% of 80 GB usable. In practice tensor parallelism uses 2, 4 or 8 GPUs, so the 72B cases land on
4 and 8. Two things stand out. At long context and high concurrency the **KV cache can exceed the weights**. And the
answer to "how much memory?" always needs three numbers: context length, concurrency and precision.

### Measured: time to first token under load

Prefill processes the whole prompt in one pass and is compute-bound. Decode then produces one token per step for
every running sequence and is memory-bound. vLLM's documentation describes chunked prefill (on by default in its V1
engine): long prefills are split and batched with decodes, and decode requests are scheduled first.

The lab sent prompts of about 1,175 tokens asking for 64 output tokens, with open-loop Poisson arrivals for
15 seconds at each rate:

| Rate (requests/s) | TTFT p50 | TTFT p99 | Mean queue time | Generated tokens/s |
|---|---|---|---|---|
| 8 | 32 ms | 271 to 405 ms | 0 | 506 to 507 |
| 64 | 99 to 102 ms | 203 to 227 ms | 0 | 3,732 to 3,740 |
| 128 | 8.1 s | 17.7 s | 7.9 s | 3,558 to 3,564 |
| 256 | 16.8 to 17.6 s | 35.4 to 36.2 s | 15.1 to 15.2 s | 4,569 to 4,625 |

(Runs 1 and 2; the p99 at 8 requests/s includes a few slow first requests after start-up.)

Up to 64 requests per second the GPU kept up: about 75,000 prompt tokens per second of prefill, with median TTFT
around 100 ms and no queueing. Between 64 and 128 it passed its capacity. Requests then waited in vLLM's queue, and time to first
token became the queue time, seconds instead of milliseconds, while generated tokens per second barely rose.

**That is why TTFT rises under load.** TTFT is queue time plus prefill time. Prefill competes with decode for the
same GPU, and once arrivals exceed what the GPU can prefill, the queue grows without limit. Time per output token
degrades more gently, because decode batches well. The fixes are capacity (more replicas, H16), admission control
(reject or shed early), shorter prompts (prefix caching for shared prefixes), and keeping long-prompt traffic in a
separate pool.

### Measured: when the KV cache runs out

At `--gpu-memory-utilization 0.33` and `--max-model-len 2048`, vLLM had room for **49,152 tokens** of KV cache. The lab
sent 64 requests at once, each with an 830-token prompt and 1,000 output tokens: about 117,000 tokens of KV cache at
peak. vLLM admitted what fitted and, as sequences grew, **preempted** running requests: 20 preemptions in each
run. Its documentation describes preempted requests as recomputed later, the default mode in the V1 engine. End-to-end
time per request was 9.3 to 9.4 s at the median and 11.8 to 11.9 s at worst for 1,000 tokens, against about
0.65 s for 128 tokens on an idle server (H14).

(A first attempt at 0.25 failed to start: after weights, activations and CUDA graphs, zero KV blocks fitted. vLLM
refuses to start without a KV cache.)

### Measured: FP8 weights

`--quantization fp8` stores weights in 8 bits. Measured against BF16, runs 1 and 2:

| | BF16 | FP8 |
|---|---|---|
| Weight memory | 0.93 GiB | 0.59 GiB |
| KV-cache tokens at the same setting | 237,568 | 262,144 |
| Generated tokens/s, 32 concurrent requests | 5,198 to 5,454 | 4,437 to 4,722 |
| Answer to "capital of France" | Paris | Paris |

FP8 saved 37% of weight memory and gave the KV cache 10% more room. On this small model it was **slower**. The
weights are a small part of the work at 0.5B parameters, and the extra conversion costs more than the bandwidth it
saves (inferred). On large models, where decode reads tens of gigabytes of weights per step, halving bytes per
parameter halves that read (H1, H8), which is where FP8 and 4-bit formats pay off. Quality must be checked per model
and task; the one-question check here is a smoke test, not an evaluation.

### Batching (from H14)

At 32 concurrent requests vLLM produced 27 to 28 times the tokens per second of one request, at 10 to 15% more
latency per request. Batching is the largest single lever on cost per token (H8). Its limits are KV-cache memory
(the preemptions above) and, eventually, compute.

## Hands-on

```bash
bash labs/24-gpu/run-h15.sh   # as H14; about 8 minutes
```

Exercises:

1. Compute the KV cache per token for a model you use. How many 32k-token conversations fit on one 80 GB GPU next to
   its weights?
2. Repeat Part A with 3,000-token prompts. At which rate does the knee move?
3. In Part B, add `--max-num-seqs 16`. Do preemptions disappear? What happens to queue time?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| TTFT climbs to seconds at peak | Arrivals above prefill capacity: queueing | `vllm:request_queue_time_seconds`, `num_requests_waiting`; scale out; admission control |
| Throughput collapses with long outputs | KV cache full: preemption and recomputation | `vllm:num_preemptions_total`, `kv_cache_usage_perc`; more memory, fewer sequences, shorter context |
| Server will not start | No room left for the KV cache | Lower `max-model-len`, raise memory share, quantise |
| Quantised model slower | Small model or unsupported kernels | Benchmark; quantise where weights dominate |
| OOM at long context | KV cache sized for average, not peak | Size for context × concurrency; cap `max-model-len` |

## Trade-offs and alternatives

| Lever | Gains | Costs |
|---|---|---|
| Larger batch | Throughput, cost per token | Per-request latency, KV memory |
| Longer context | Capability | KV memory linear in tokens |
| FP8 / 4-bit weights | Memory, bandwidth on large models | Quality risk; may be slower on small models (measured) |
| KV-cache quantisation | More sequences | Quality risk |
| Tensor parallelism | Fits large models, more bandwidth | Collective traffic (H9), more GPUs per replica |
| Prefix caching | Skips prefill for shared prefixes | Memory for cached blocks |

## Production and senior notes

- **Size with the formula, then verify with the engine's log.** vLLM states its KV-cache tokens at start-up; the
  formula matched to about 1%.
- **Plan capacity on prefill, not just decode.** The knee in the lab came from prompt tokens per second.
- **Watch queue time.** It is the leading indicator of TTFT SLO breaches.
- **Quantise for memory first, speed second, and measure both.**

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Memory = model size." | KV cache can exceed weights at long context and concurrency (72B: 160 GiB of KV against 135 GiB of weights, computed). |
| "TTFT is model speed." | Under load it is mostly queue time (measured: about 100 ms below the knee, 8 s past it). |
| "Quantisation always speeds things up." | FP8 was slower on the 0.5B model (measured). |
| "Out of KV cache means errors." | vLLM preempts and recomputes; latency suffers instead. |

## Interview section

### Say it out loud (about 60 seconds)

> Memory is weights plus KV cache plus overhead. KV per token is 2 × layers × KV heads × head dim × bytes. For a 72B
> model with 8 KV heads that's 320 KiB, so 16 users at 32k context need 160 GiB of cache on top of 135 GiB of weights.
> I checked the formula against vLLM: it predicted the engine's 237,568-token cache to about 1%. Time to first token
> is queue plus prefill. In my lab it stayed around 100 milliseconds up to 64 requests per second of 1,175-token
> prompts, then jumped to eight seconds of queueing at 128, while throughput barely moved. When the KV cache runs out vLLM
> preempts and recomputes, so latency stretches rather than requests failing. FP8 cut weight memory by 37% but was
> slower on a 0.5B model; it pays off where weights dominate.

### Fundamental

**Q1. Compute the KV cache per token for a model with 32 layers, 8 KV heads, head dimension 128, BF16.**
2 × 32 × 8 × 128 × 2 = 131,072 bytes, 128 KiB per token.

### Senior

**Q2. Why does TTFT rise under load while time per token barely changes?** TTFT includes queueing and compute-bound
prefill. Once arrivals exceed prefill capacity the queue grows. Decode batches well, so each step serves more
sequences at little extra cost.

**Q3. A service's latency degrades sharply only for long conversations. What do you suspect?** KV-cache pressure:
preemptions and recomputation. Check `num_preemptions_total` and KV usage; cap context, add memory or replicas,
reduce concurrency per replica.

### Staff

**Q4. Size the fleet for a 70B-class model, 32k context, 2,000 concurrent users, at a TTFT SLO.** Compute KV per
token from the config, then KV per replica at its concurrency, then weights per replica. Pick tensor-parallel width
so weights plus KV fit with headroom. Measure one replica's prefill capacity in tokens per second and its knee. Size
replicas so that peak prompt tokens per second stays under the knee with margin, and add autoscaling on queue time
(H16).

## One-screen cheat sheet

| | |
|---|---|
| KV per token | 2 × layers × KV heads × head dim × bytes |
| Memory | weights + KV (context × concurrency × KV/token) + activations, graphs |
| Lab check | 12,288 B/token × 237,568 = 2.72 GiB vs 2.75 GiB left (formula within ~1%) |
| Examples | 7B: 56 KiB/token; 72B: 320 KiB/token; 72B @ 32k × 16 = 160 GiB KV (computed) |
| TTFT | queue + prefill; lab knee between 64 and 128 req/s of 1,175-token prompts |
| KV runs out | vLLM preempts and recomputes; latency rises |
| FP8 | −37% weight memory, +10% KV tokens, slower on 0.5B (measured) |

## Self-check

1. Why does grouped-query attention matter for serving?
2. What happened to TTFT between 64 and 128 requests per second, and why?
3. Why can FP8 be slower on a small model?

<details markdown="1"><summary>Answers</summary>

1. The KV cache scales with KV heads, not query heads; fewer KV heads means more sequences or longer context in the
   same memory (7 times smaller here).
2. It went from about 100 ms to about 8 s at the median, because arrivals exceeded the GPU's prefill capacity and
   requests queued.
3. Weights are a small part of the work, so the conversion overhead outweighs the bandwidth saved (inferred).

</details>

## Sources

- vLLM documentation: Optimization and Tuning (preemption, recompute mode, chunked prefill); Automatic Prefix
  Caching. <https://docs.vllm.ai/en/latest/configuration/optimization.html>,
  <https://docs.vllm.ai/en/latest/features/automatic_prefix_caching.html>
- W. Kwon et al., "Efficient Memory Management for Large Language Model Serving with PagedAttention", SOSP 2023.
  <https://arxiv.org/abs/2309.06180>
- Qwen2.5 model configurations (0.5B, 7B, 72B Instruct) on Hugging Face. <https://huggingface.co/Qwen>
- Handbook lab: `labs/24-gpu/run-h15.sh` and `h15_bench.py`, runs 1 and 2 on 2026-12-05 (vLLM v0.34.0 by digest,
  Qwen2.5-0.5B-Instruct at revision 7ae55760, RTX 4070 Laptop GPU).
