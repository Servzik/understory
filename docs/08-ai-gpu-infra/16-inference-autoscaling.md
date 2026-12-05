# H16 Inference autoscaling and cold start

**Reading time:** 25 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [H15](15-inference-performance.md) (the TTFT knee), [C22](../03-kubernetes/22-autoscaling.md)
(HPA and KEDA).

**Progress**

- [ ] I can explain why GPU utilisation is a poor scaling signal, with numbers
- [ ] I can pick a scaling signal for an LLM service and wire it to an autoscaler
- [ ] I can break a replica's cold start into phases and shorten each
- [ ] I can design scale-from-zero and say what it costs

## Why this exists

Autoscaling inference is where general Kubernetes knowledge goes wrong. The obvious signal, GPU utilisation, is
nearly useless, and a new replica takes more than a minute to serve its first token, so reacting late means thousands
of queued requests. Interviewers ask:

- Why is GPU utilisation a bad scaling signal?
- How do you scale from zero?
- What dominates cold start?

This chapter measures both halves with vLLM on the authoring machine's GPU (as in H14 and H15): the signals as load
crosses the knee, and a replica's start-up taken apart. Lab: `labs/18-llm-telemetry/run-h16.sh`, runs 1 and 2 on
2026-12-05.

## Mental model

```text
 demand ──► waiting requests (vLLM: num_requests_waiting) ──► autoscaler (HPA via KEDA / Knative KPA)
                │                                                   │ decides
                │ TTFT = queue + prefill                            ▼
                │                                 node? (cluster autoscaler or spare GPU node)  minutes
                │                                 image pull (10 GB here)                         minutes
                └── keeps growing until the new replica is ready:  process start → weights → compile → graphs → KV → ready  ~40 to 74 s here
```

Scale on what predicts latency (waiting requests, queue time, in-flight requests per replica). Then make the new
replica arrive in time: headroom, faster starts, and warm nodes.

## How it actually works

### Measured: what each signal says as load rises

vLLM served 1,175-token prompts (64 output tokens) at fixed rates while the lab sampled GPU utilisation from
`nvidia-smi` and vLLM's own gauges every second (medians over each 15-second run; runs 1 and 2):

| Rate (requests/s) | GPU utilisation | Running | Waiting (median, max) | KV-cache use | TTFT p50 | Generated tokens/s |
|---|---|---|---|---|---|---|
| 8 | 96 to 98% | 2 | 0, 0 | 0.5 to 0.6% | 33 to 36 ms | 506 |
| 64 | 96 to 98% | 65 to 106 | 0, 0 | 2.8 to 4.1% | 100 to 129 ms | 3,716 to 3,736 |
| 128 | 99% | 246 to 250 | 198 to 403, up to 807 | 9.0% | 5.5 to 6.0 s | 3,816 to 4,072 |
| 256 | 99% | 240 to 246 | 463 to 533, up to 1,379 | 7.4 to 8.9% | 10.2 to 17.5 s | 4,624 to 4,687 |

**GPU utilisation read 96 to 98% at 8 requests per second**, with two requests in flight and the KV cache under
1% used. It read the same at 64 (healthy) and at 128 (overloaded). `utilization.gpu` is the share of time some kernel
was running, so a lightly loaded server that is always computing something reads nearly 100%. It cannot tell "busy
and fine" from "busy and drowning".

**Waiting requests can.** There were none at 64 requests per second and hundreds at 128, with TTFT rising from about
0.1 s to 5.5 s and more alongside them. Running requests also stopped growing at about 250, the engine's limit on
concurrent sequences, which is the point at which extra demand becomes queue. KV-cache use stayed under 10% here
because prompts were short relative to the cache; with long contexts it becomes the binding limit (H15), and it is
worth scaling on too.

KServe's documentation makes the same point from experience: GPU utilisation fluctuates and makes a hard scaling
signal, so it scales on concurrency (in-flight requests per pod) through the Knative autoscaler.

### Scaling signals in practice (documentation)

| Signal | Source | Use |
|---|---|---|
| Waiting requests, queue time | `vllm:num_requests_waiting`, `vllm:request_queue_time_seconds` | Primary: predicts TTFT; scale out when non-zero for a short window |
| In-flight requests per replica (concurrency) | Knative/KServe KPA, gateway metrics | Primary for request-driven autoscaling |
| KV-cache use | `vllm:kv_cache_usage_perc` | Secondary: long-context services |
| Tokens per second | `vllm:generation_tokens_total` rate | Capacity planning, not scaling (it plateaus) |
| GPU utilisation | DCGM, `nvidia-smi` | Health and cost dashboards, not scaling (measured) |

Wiring: **KEDA's Prometheus scaler** takes a PromQL query and a `threshold`, feeds the HPA KEDA creates, and with
`activationThreshold` decides when to scale from and to zero. **Knative's KPA** (used by KServe) targets concurrency or
requests per second per replica. It averages over a 60-second stable window, with a 6-second panic window for bursts
(KServe documentation), and is the autoscaler that supports scale to zero in Knative.

### Measured: cold start, taken apart

The lab started the same server five ways. vLLM's timestamped log gives the phases (seconds, runs 1 and 2):

| Variant | Ready | Before engine start | Weights | torch.compile | CUDA graphs | Engine init | ms per token after |
|---|---|---|---|---|---|---|---|
| default | 70, 74 | 31, 34 | 3.5, 3.3 | 11.8, 11.7 | 4, 5 | 24.7, 27.1 | 7.1, 6.6 |
| empty compile-cache volume (filled) | 67, 66 | 31, 31 | 3.1, 3.1 | 11.0, 10.2 | 4, 4 | 23.6, 22.3 | 8.7, 7.0 |
| compile cache reused | 51, 48 | 26, 22 | 3.3, 3.2 | 0.7, 0.7 | 4, 4 | 13.9, 12.7 | 7.4, 7.0 |
| reused + `--kv-cache-memory` | 40, 43 | 21, 21 | 3.3, 3.2 | 0.8, 0.7 | 4, 4 | 7.0, 8.8 | 7.0, 7.9 |
| `--enforce-eager` | 54, 51 | 34, 31 | 3.1, 2.9 | 0, 0 | 0, 0 | 8.8, 8.1 | 16.5, 17.1 |

(A development run of the same script was faster throughout, 57 s by default; Docker Desktop start-up times vary.)

What dominates:

- **Before the engine even starts** (process start, Python imports, CUDA initialisation, API server set-up): about
  21 to 34 seconds, the largest single block, in every variant.
- **torch.compile**: 10 to 12 seconds, cut to under a second by a persisted compile cache. vLLM's documentation
  describes the cache under `~/.cache/vllm`, which can be copied between machines or baked into an image. Reusing it
  made the replica ready 16 to 26 seconds sooner than the default.
- **Weights**: under 3 seconds for 1 GB from a local cache, but 128 seconds when downloaded (H14). For large models,
  getting weights onto the node dominates everything else: tens to hundreds of gigabytes.
- **CUDA graphs**: 4 to 5 seconds. `--enforce-eager` skips compile and graphs and started 16 to 23 seconds sooner
  than the default, but then decoded at about 2.4 times the time per token. A bad trade for a serving replica.
- **Memory profiling**: `--kv-cache-memory` (vLLM prints the value to use) cut engine initialisation further: ready in
  40 and 43 s with both caches, against 70 and 74 s by default.

Not measured here but larger in production: image pull (10 GB compressed here) and node provisioning if no GPU node
is free.

### Computed: why reaction time matters

The replica's knee was between 64 and 128 requests per second (H15). At 128 requests per second against roughly
70 of capacity, about 58 requests per second pile up while a new replica starts. Over a 40 to 74 s cold start that
is about 2,300 to 4,300 queued requests (computed), plus however long detection, scheduling and image pull take.
Hence: scale on waiting requests with a short window, keep headroom (a minimum of warm replicas above zero for
latency-sensitive services), keep images on nodes, and keep weights and compile caches local.

### Scale from zero (documentation)

Scale-to-zero saves an idle GPU-hour (H8), at the cost of a cold start on the next request. Two parts are needed:

- **Something to hold requests while nothing runs.** Knative's activator and KServe build on the KPA, which is the
  only Knative autoscaler that supports scale to zero; it is configured globally, with grace and retention periods.
  KEDA's activation phase decides scaling from and to zero from the scaler's value.
- **A tolerable first request.** Here the first request waited the whole cold start: 40 s at best, 70 to 74 s by
  default, more with an image pull or a new node. Scale to zero suits batch and internal endpoints, and rarely interactive
  chat with a TTFT SLO.

## Hands-on

```bash
bash labs/24-gpu/run-h14.sh                 # once: image and weights
bash labs/18-llm-telemetry/run-h16.sh       # about 10 minutes
```

Exercises:

1. Write the KEDA ScaledObject for a vLLM Deployment that scales on `sum(vllm:num_requests_waiting)` with a threshold
   of 5 and an activation threshold of 1.
2. Bake the compile cache from the lab into a derived image. How much sooner is the replica ready?
3. Set `--max-num-seqs 64` and repeat Part 2. When do waiting requests appear now?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| HPA on GPU utilisation never scales, or always does | Utilisation is near 100% under any load (measured) | Scale on waiting requests or concurrency |
| TTFT spikes for a minute after traffic jumps | Cold start longer than the burst's patience | Headroom, faster starts, warm pool, predictive scaling |
| New replicas take many minutes | No free GPU node; image pull; weight download | Warm nodes, pre-pulled images, local weight cache |
| First request after idle times out | Scale-to-zero with a long cold start | Minimum replicas 1 for interactive services |
| Scale-down kills in-flight streams | No drain on scale-in | Termination grace period longer than the longest request (C23) |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Scale on waiting requests | Tracks latency | Reacts only once queueing starts; needs short windows |
| Concurrency target (KPA) | Proactive per replica | Needs a target from load tests |
| Minimum replicas above zero | No cold starts | Idle GPU-hours |
| Scale to zero | Cheapest when idle | First request waits the cold start |
| `--enforce-eager` | Faster start | Slower decode (measured ~2.4x per token) |
| Persisted compile cache and preset KV memory | 30 s sooner (measured) | Cache management per model and version |

## Production and senior notes

- **Remove GPU utilisation from autoscaling.** Keep it on dashboards for cost and health.
- **Load-test each model to find its knee,** then set the concurrency or waiting-request target below it.
- **Treat cold start as a budget:** node, image, weights, process, compile, graphs, KV. Measure each with timestamps.
- **Keep weights close.** Node-local caches or pre-staged volumes turn minutes into seconds for large models.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Scale when GPU utilisation exceeds 80%." | It read 96 to 98% at 8 requests per second with two requests in flight (measured). |
| "Cold start is loading the weights." | For a 1 GB cached model, weights took about 3 s of 70 (measured); process start took about 30. |
| "Eager mode is free speed at start-up." | It saved about 20 seconds and made each token about 2.4 times slower (measured). |
| "Scale to zero is fine with a fast autoscaler." | The first request still waits the whole cold start. |

## Interview section

### Say it out loud (about 60 seconds)

> GPU utilisation is the wrong scaling signal: it measures whether any kernel is running, not how much work is
> waiting. On my GPU it read 98% at 8 requests per second with two requests in flight, and the same at 128 when the
> queue was hundreds deep. Waiting requests and queue time separate healthy from overloaded, so I scale on those, or
> on concurrency per replica like KServe's KPA. Cold start matters as much as the signal. A vLLM replica of a small
> model took about 70 seconds by default, nearly half of it process and CUDA start-up before the engine even began.
> A persisted compile cache and a preset KV-cache size cut that to about 40. For big models the weights and image dominate. Scale-to-zero needs an
> activator to hold requests, and the first request waits the whole cold start, so I keep at least one warm replica
> for interactive services.

### Fundamental

**Q1. What should an LLM service scale on?** Waiting requests or queue time, or in-flight requests per replica
against a target found by load testing; KV-cache use for long-context services.

### Senior

**Q2. How do you scale from zero, and what does it cost?** An activator or scaler holds or detects the first request
(Knative's KPA and activator, KEDA activation). The cost is a full cold start on that request: node, image, weights,
process, compile, graphs. Here that was 40 to 74 s for a cached 1 GB model.

**Q3. What dominates cold start and how do you cut it?** For large models, moving weights and images. Once local,
process start, compilation and graph capture. Cut them with pre-pulled images, local weight caches, persisted compile
caches and warm nodes.

### Staff

**Q4. Design autoscaling for a chat service with a 1-second TTFT SLO and a daily 5x peak.** Load-test the replica
knee. Keep enough warm replicas for the trough plus one. Scale on waiting requests with a short window, plus a
schedule ahead of the daily peak. Keep spare GPU nodes or a warm pool, pre-pull images, cache weights and compile
artefacts on nodes, and alert on queue time before TTFT.

## One-screen cheat sheet

| | |
|---|---|
| Bad signal | GPU utilisation: 96 to 98% at 8 req/s, 2 running (measured) |
| Good signals | `num_requests_waiting`, queue time, in-flight per replica; KV use for long context |
| Wiring | KEDA Prometheus scaler (threshold, activationThreshold); Knative/KServe KPA (concurrency, 60 s stable, 6 s panic) |
| Cold start (0.5B, cached) | default 70 to 74 s; compile cache 48 to 51 s; + preset KV memory 40 to 43 s; eager ~52 s but 2.4x per token (measured) |
| Phases | node → image → weights → process (~21 to 34 s) → compile (~10 to 12 s) → graphs (~4 s) → KV → ready |
| Scale to zero | activator holds requests; first request pays the full cold start |

## Self-check

1. Why does GPU utilisation read nearly 100% at light load?
2. Which cold-start phase did a persisted compile cache remove, and how much did it save?

<details markdown="1"><summary>Answers</summary>

1. It reports the fraction of time any kernel was running, and the engine runs a step whenever any request is active,
   so light load keeps it near 100%.
2. torch.compile: 10 to 12 seconds of compile, and 16 to 26 seconds of time to ready (measured).

</details>

## Sources

- vLLM documentation: Optimization and Tuning (compile cache, `--kv-cache-memory`); Metrics.
  <https://docs.vllm.ai/en/latest/configuration/optimization.html>
- KEDA: Scaling Deployments; Prometheus scaler. <https://keda.sh/docs/latest/concepts/scaling-deployments/>,
  <https://keda.sh/docs/latest/scalers/prometheus/>
- Knative: Configuring scale to zero; Supported autoscaler types.
  <https://knative.dev/docs/serving/autoscaling/scale-to-zero/>
- KServe: Autoscaling with the Knative Pod Autoscaler.
  <https://kserve.github.io/website/docs/model-serving/predictive-inference/autoscaling/kpa-autoscaler>
- Handbook lab: `labs/18-llm-telemetry/run-h16.sh` (with `labs/24-gpu/h15_bench.py`), runs 1 and 2 on 2026-12-05.
