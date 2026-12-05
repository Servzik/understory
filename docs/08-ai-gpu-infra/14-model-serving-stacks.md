# H14 Model serving stacks

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [H13](13-training-vs-inference.md) (inference platforms), [C16](../03-kubernetes/16-service-mesh.md)
or any Gateway API background.

**Progress**

- [ ] I can place each piece of an LLM serving stack: engine, server, platform, router, gateway
- [ ] I can compare vLLM, Triton, TensorRT-LLM and KServe, and the Kubernetes-native LLM projects
- [ ] I can say where routing and the gateway sit, and why LLM traffic needs inference-aware routing
- [ ] I can run an LLM engine and read what it tells you at start-up

## Why this exists

"Which serving stack?" is a standard AI-infra interview question, and the names overlap: some are engines, some are
servers, some are Kubernetes platforms, and some are routers. Interviewers ask:

- Which stack for which workload?
- Where do routing and the gateway sit?

This chapter sorts the names into layers, runs one engine for real (vLLM v0.34.0 serving Qwen2.5-0.5B-Instruct on
the authoring machine's 8 GB GPU), and describes the rest from their documentation. Lab: `labs/24-gpu/run-h14.sh`,
runs 1 and 2 on 2026-12-05, 7/7 checks each.

## Mental model

```text
 clients ─► AI gateway (auth, quotas, provider routing: LiteLLM, Gloo AI Gateway, Apigee ...)
              │
              ▼
           inference gateway (Gateway API + Inference Extension: InferencePool + Endpoint Picker)
              │   picks a pod by KV-cache use, queue length, LoRA adapters, prefix affinity
              ▼
           platform layer (KServe InferenceService, llm-d, Helm charts, NVIDIA Dynamo ...): deploy, scale, upgrade
              │
              ▼
           model server / engine (vLLM, SGLang, TensorRT-LLM trtllm-serve; Triton for multi-framework)
              │   continuous batching, paged KV cache, kernels, parallelism
              ▼
           GPUs (H1 to H5)
```

The engine decides how fast a GPU serves tokens. The router decides which GPU gets each request. The gateway decides
who may send requests and to which model. Most "which stack" confusion goes away once each name is put in its layer.

## How it actually works

### The engines (documentation, measured)

- **vLLM** is an open-source engine and server, which its documentation says originated at UC Berkeley's Sky
  Computing Lab. It offers PagedAttention for KV-cache memory, continuous batching, chunked prefill and prefix caching,
  CUDA graphs, many quantisation formats, and tensor, pipeline, data, expert and context parallelism. It serves an
  OpenAI-compatible API, an Anthropic Messages API and gRPC, and supports 200+ model architectures and many
  accelerators.
- **TensorRT-LLM** is NVIDIA's engine with optimised kernels and in-flight batching, served with `trtllm-serve`.
  Its documentation is largely deployment guides for specific models on Hopper and Blackwell.
- **SGLang** is listed by llm-d as a supported engine, with RadixAttention and hierarchical caching.
- **Triton Inference Server** is a general open-source inference server for many frameworks (TensorRT, PyTorch, ONNX,
  OpenVINO, Python and others), for real-time, batched, ensemble and streaming queries. It is the choice when one
  server must host non-LLM models too, and it can host LLM backends.

### Measured: vLLM on one 8 GB GPU

`vllm/vllm-openai` v0.34.0 (by digest), `--max-model-len 4096 --gpu-memory-utilization 0.6`, Qwen2.5-0.5B-Instruct
pinned to a Hugging Face revision. Runs 1 and 2 (weights cached; the very first run spent 128 s downloading them):

| What vLLM reported or did | Measured |
|---|---|
| Ready (until `/health` answered) | 53 and 54 s (190 s on the first run, with the download) |
| Model loading | 0.93 GiB, 2.7 to 2.9 s |
| KV cache | 3.14 GiB available: **237,568 tokens**, "maximum concurrency for 4,096 tokens per request: 58.00x" |
| CUDA graph capture | 3 s, 0.39 GiB |
| Engine init (profile, KV cache, warm-up) | 17.4 to 17.8 s, of which compilation 7.7 to 7.9 s |
| GPU memory used while serving | 4,597 of 8,188 MiB |
| Chat completion, "capital of France" | `Paris` |
| Streamed completion, 128 tokens | time to first token 14 and 36 ms; **5.01 ms per output token** |

Throughput with concurrent requests, each generating exactly 128 tokens:

| Concurrent requests | Tokens per second | Median request latency |
|---|---|---|
| 1 | 189 to 197 | 0.65 to 0.68 s |
| 8 | 1,530 to 1,533 | 0.66 to 0.67 s |
| 32 | 5,332 to 5,342 | 0.74 to 0.75 s |

Thirty-two concurrent requests got 27 to 28 times the tokens per second of one, while each request took only 10 to
15% longer. That is continuous batching on the memory-bound decode H1 measured: each step reads the weights once
for every sequence in the batch (H15 goes deeper). Two operational lessons came out of start-up. A server takes about
a minute to become ready even for a 1 GB model, so Kubernetes needs startup probes and pre-pulled images. And the KV
cache, not the weights, takes most of the memory budget.

The server's `/metrics` endpoint exposed 57 metric names prefixed `vllm:`. Among them: `vllm:time_to_first_token_seconds`,
`vllm:inter_token_latency_seconds`, `vllm:request_queue_time_seconds`, `vllm:e2e_request_latency_seconds`,
`vllm:num_requests_running`, `vllm:num_requests_waiting`, `vllm:kv_cache_usage_perc`,
`vllm:prefix_cache_hits_total` and `vllm:num_preemptions_total`. These feed routing (below), autoscaling (H16) and
telemetry (H17).

### The platform layer (documentation)

- **KServe** is a Kubernetes inference platform for generative and predictive models. For LLMs its Hugging Face
  runtime uses vLLM as the engine, exposes OpenAI-compatible endpoints and falls back to a plain Hugging Face backend
  for unsupported models. It adds request-based autoscaling, KV-cache offloading, canary rollouts and InferenceGraph
  pipelines.
- **vLLM's own Kubernetes guide** shows plain Deployments and points to alternatives: Helm, NVIDIA Dynamo, llm-d,
  KServe, Kthena, LeaderWorkerSet (multi-node serving), AIBrix and others.
- **llm-d** (1.0) packages a router, model servers (vLLM, SGLang, TensorRT-LLM) and prefill/decode disaggregation for
  Kubernetes.

### Routing and the gateway (documentation)

Round-robin load balancing works badly for LLMs. Requests differ by orders of magnitude in cost, a server with a
full KV cache queues new requests, and a server that already holds a prompt's prefix in cache answers it much faster.
The Kubernetes answer is the **Gateway API Inference Extension**, an official Kubernetes project:

- An **InferencePool** (v1, stable) is a group of model-server pods with the same model, accelerator and server, used
  as a Gateway API backend in place of a Service.
- An **Endpoint Picker** (EPP), reached through Envoy's external-processing protocol, scores pods by metrics such as
  KV-cache utilisation, queue length and active LoRA adapters, and picks one per request. With `failureMode: FailOpen`
  the gateway forwards requests even if the EPP is down.
- It turns Gateway API implementations that support ext-proc (Envoy Gateway, kgateway, GKE Gateway and others) into
  inference gateways. Higher-level **AI gateways** (LiteLLM, Gloo AI Gateway, Apigee) sit in front for
  authentication, quotas and routing between self-hosted models and model providers.

llm-d's router is built on the same interfaces and adds flow control (priority queues, fair share, overload
protection) and a latency predictor for TTFT and per-token SLOs.

So, **where does routing sit?** Two places. An AI gateway at the edge decides which model or provider a request may
use and enforces tenant quotas. An inference gateway in the cluster picks the model-server pod using the engines'
metrics. The engine then batches what it receives.

### Choosing (handbook recommendation)

| Workload | Choose | Because |
|---|---|---|
| Open-weight LLMs on Kubernetes, general | vLLM behind the Inference Extension (or llm-d), on Deployments or KServe | Widest model support, OpenAI API, metrics for routing |
| Maximum throughput on NVIDIA Hopper/Blackwell for a fixed model | TensorRT-LLM (`trtllm-serve`), possibly via llm-d or Dynamo | Specialised kernels; more build and tuning effort |
| Many model types (vision, tabular, ensembles) on one server | Triton, with an LLM backend where needed | Multi-framework serving |
| A platform team wanting one CRD for predictive and generative models | KServe | InferenceService, autoscaling, canaries, pipelines |
| Large models across nodes, prefill/decode disaggregation | llm-d or NVIDIA Dynamo with vLLM, SGLang or TensorRT-LLM; LeaderWorkerSet for multi-node pods | Purpose-built for distributed serving |

## Hands-on

```bash
bash labs/24-gpu/run-h14.sh   # NVIDIA GPU with 8 GB, Docker; ~10 GB image and ~1 GB of weights the first time
```

Exercises:

1. Raise `--gpu-memory-utilization` to 0.8. How many KV-cache tokens does vLLM report now?
2. Run 64 and 128 concurrent requests with `h14_client.py`. Where does tokens per second stop growing, and what
   happens to latency?
3. Read `/metrics` during a load and find `vllm:num_requests_waiting`. When is it non-zero?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Pod killed during start-up | Liveness probe before the model is loaded (about a minute here) | Startup probe; pre-pulled images; cached weights |
| Out of memory at start | `gpu-memory-utilization` too high for other processes, or KV cache too large | Lower it; smaller `max-model-len` |
| Latency high while GPUs idle elsewhere | Round-robin routing ignores KV cache and queues | Inference Extension or an LLM-aware router |
| Some requests very slow | Long prompts or outputs queued behind short ones | Admission and flow control; separate pools by request class |
| Model download on every start | No weight cache | Volume or PVC for the Hugging Face cache; pin the revision |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| vLLM | Breadth, speed of new model support, OpenAI API | Fast-moving project; configuration surface |
| TensorRT-LLM | Peak NVIDIA performance | Model-specific builds and tuning |
| Triton | One server for many frameworks | More moving parts for pure LLM serving |
| KServe | Platform features and a single CRD | Another control plane |
| Inference Extension | LLM-aware routing on standard Gateway API | Endpoint Picker to operate |

## Production and senior notes

- **Separate the layers in design reviews.** Engine, platform, router and gateway each have owners and failure modes.
- **Make start-up boring.** Pre-pull images, cache or bake weights, pin revisions, and use startup probes. A
  1 GB model took 53 seconds to become ready; large models take far longer.
- **Route on engine metrics.** Queue length and KV-cache use predict latency better than CPU or request counts.
- **Treat the KV cache as the capacity unit.** vLLM's "maximum concurrency" line is the number to plan with.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "KServe and vLLM are alternatives." | KServe's LLM runtime uses vLLM; they are different layers. |
| "A normal Service load-balances LLMs fine." | It ignores KV-cache and queue state; the Inference Extension exists for that. |
| "Model weights are the memory problem." | Here 0.93 GiB of weights against 3.14 GiB of KV cache (measured). |
| "One request at a time is the honest benchmark." | Concurrency multiplied tokens/s 27 times at almost the same latency (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> I think of serving in layers. The engine, vLLM, SGLang or TensorRT-LLM, does continuous batching and paged KV
> cache, and decides how many tokens a GPU makes. A platform like KServe or llm-d deploys and scales it. An inference
> gateway, the Kubernetes Gateway API Inference Extension, picks a pod per request from engine metrics: KV-cache use,
> queue length, LoRA adapters. An AI gateway in front handles tenants, quotas and providers. I ran vLLM on an 8 GB GPU
> with a 0.5B model. It was ready in under a minute, gave the KV cache 3.1 GiB, room for 237,000 tokens, and served
> one stream at 5 ms per token. Thirty-two concurrent requests got 28 times the throughput at 10 to 15% more latency. My
> default is vLLM behind the Inference Extension. I'd reach for TensorRT-LLM for peak throughput on a fixed model,
> and Triton when one server must host many model types.

### Fundamental

**Q1. What does an LLM serving engine do beyond running the model?** Continuous batching across requests, KV-cache
memory management, scheduling of prefill and decode, kernels, quantisation and parallelism. Those decide throughput.

### Senior

**Q2. Where do routing and the gateway sit?** An AI gateway at the edge for identity, quotas and model or provider
choice. An inference gateway in the cluster: Gateway API with an InferencePool backend and an Endpoint Picker that
chooses a pod by engine metrics. Then the engine batches what it receives.

### Staff

**Q3. Design the serving stack for 30 open-weight models with very different traffic.** One InferencePool per model
and accelerator type behind an inference gateway, with an AI gateway for tenants and quotas. vLLM by default,
TensorRT-LLM for the two or three highest-volume models. Weights cached on nodes and revisions pinned. Autoscaling on
queue and KV-cache metrics (H16), LoRA adapters for small variants, and per-model SLOs on TTFT and time per token
(H17).

## One-screen cheat sheet

| | |
|---|---|
| Layers | AI gateway → inference gateway (InferencePool + EPP) → platform (KServe, llm-d, Helm) → engine (vLLM, SGLang, TRT-LLM; Triton) → GPU |
| vLLM | PagedAttention, continuous batching, prefix caching, CUDA graphs; OpenAI API; /metrics |
| Lab | ready 53 s; KV cache 3.14 GiB = 237,568 tokens; TTFT 14 to 36 ms; 5.0 ms/token; 32 concurrent → 5,340 tok/s (×28) |
| Routing | EPP scores pods by KV-cache use, queue length, LoRA; ext-proc; InferencePool v1 |
| Choose | vLLM default; TRT-LLM peak NVIDIA; Triton multi-framework; KServe platform CRD; llm-d / Dynamo distributed |

## Self-check

1. Why did 32 concurrent requests cost each request only 10 to 15% more time?
2. What does the Endpoint Picker need from the engine?

<details markdown="1"><summary>Answers</summary>

1. Decode is memory-bound: each step reads the weights once whatever the batch size, so the batch shares that cost
   (H1, H15).
2. Metrics per pod, such as KV-cache utilisation, queue length and active LoRA adapters, served in the protocol the
   project defines for model servers.

</details>

## Sources

- vLLM documentation: home (features), Using Kubernetes, Metrics. <https://docs.vllm.ai/en/latest/>,
  <https://docs.vllm.ai/en/latest/deployment/k8s.html>, <https://docs.vllm.ai/en/latest/usage/metrics.html>
- vllm-project/vllm v0.34.0 release. <https://github.com/vllm-project/vllm/releases>
- NVIDIA Triton Inference Server documentation.
  <https://docs.nvidia.com/deeplearning/triton-inference-server/user-guide/docs/index.html>
- NVIDIA TensorRT-LLM documentation. <https://nvidia.github.io/TensorRT-LLM/>
- KServe: home; generative inference overview. <https://kserve.github.io/website/>,
  <https://kserve.github.io/website/docs/model-serving/generative-inference/overview>
- Kubernetes Gateway API Inference Extension: overview, API overview, InferencePool.
  <https://gateway-api-inference-extension.sigs.k8s.io/>
- llm-d: architecture. <https://llm-d.ai/docs/architecture>
- Qwen/Qwen2.5-0.5B-Instruct (Apache-2.0), revision `7ae557604adf67be50417f59c2c2f167def9a775`.
  <https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct>
- Handbook lab: `labs/24-gpu/run-h14.sh` and `h14_client.py`, runs 1 and 2 on 2026-12-05.
