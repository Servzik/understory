# Interview bank: LLM serving and AI platforms

Entries for Part H's platform and serving chapters (H13 to H16): training against inference platforms, serving
stacks, inference performance and autoscaling. Telemetry is in [LLM and GPU observability](llm-observability.md). Answer aloud before opening each block. Tags use the format
`track · level · topic`. Questions worked inside a chapter's interview section are not repeated here.

Numbers marked measured come from the handbook's labs on one RTX 4070 Laptop GPU (`labs/24-gpu`). Use them for their
ratios, not as benchmarks.

---

### LS-01 Should training and inference share a GPU cluster?

`ML platform · senior · platform design`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Reasoning from workload properties and evidence.

**Strong spoken answer.** They can share tooling, but they should not share pools. Training wants 8-GPU NVLink nodes,
queues, gangs and checkpoint-coordinated drains. Inference wants the smallest GPU that fits, autoscaling and rolling
drains. They also interfere when both are heavy. On one GPU I measured a batch-512 inference service's median latency
rising 1.6 times next to a training loop, and the training losing 37%. A batch-1 service barely noticed and cost
training about 8%. So I separate pools and put only preemptible batch inference on spare training capacity.

**Follow-up chain.**

1. *How do you use idle training GPUs?* Low-priority batch inference or evaluation through Kueue, preempted when
   training needs the capacity.

**Weak answer and red flags.** "It's all just GPUs."

**Chapter:** [H13](../08-ai-gpu-infra/13-training-vs-inference.md).

</details>

---

### LS-02 What is the SLO of a training platform?

`SRE, ML platform · senior · SLOs`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Choosing SLIs that match users' needs.

**Strong spoken answer.** Not uptime. Users want trained models, so I measure goodput, the productive share of
allocated GPU-hours per job class. Alongside it: admission wait by priority, time to restart after a node failure,
work lost per failure against the checkpoint interval, and collective bandwidth against the pool's baseline. Each
gets an objective and an error budget that failures, preemptions and queueing spend.

**Follow-up chain.**

1. *How do you measure goodput?* Step progress or checkpoint timestamps against the job's allocated time, per job.

**Weak answer and red flags.** "99.9% of the API is up."

**Chapter:** [H13](../08-ai-gpu-infra/13-training-vs-inference.md).

</details>

---

### LS-03 What are the SLIs of an LLM inference service?

`SRE · fundamental · SLOs`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** LLM-specific latency metrics.

**Strong spoken answer.** Time to first token, which users feel as responsiveness. Time per output token, the
streaming speed. Error rate, and availability per model endpoint, all stated at a target load and prompt mix. Plus
cost per million tokens as an efficiency target, because GPU time is the dominant cost.

**Follow-up chain.**

1. *Why not just request latency?* A request's total time depends on how many tokens it generates; TTFT and time per
   token separate the queue and prefill from decoding (H15).

**Weak answer and red flags.** Only average latency.

**Chapter:** [H13](../08-ai-gpu-infra/13-training-vs-inference.md).

</details>

---

### LS-04 How do failures differ between training and inference?

`SRE · fundamental · reliability`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Blast radius of a GPU failure.

**Strong spoken answer.** In synchronous training one GPU failure stops the whole job. Recovery is a restart from the
last checkpoint on healthy nodes, so the costs are lost work and restart time, and checkpoint frequency and fast
rescheduling are the defences. In inference a failed replica loses only its in-flight requests. The load balancer and
retries hide it, and spare capacity, spreading and health checks are the defences.

**Follow-up chain.**

1. *And a slow GPU?* In training it's a straggler that slows every rank (H10); in inference it's a slow replica that
   load balancing can route around.

**Weak answer and red flags.** Treating both as stateless services.

**Chapter:** [H13](../08-ai-gpu-infra/13-training-vs-inference.md).

</details>

---

### LS-05 How do cost models differ for training and inference GPUs?

`Platform, FinOps · senior · cost`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Matching purchasing to demand shape.

**Strong spoken answer.** Training demand is planned and steady while jobs run: reserve or book blocks for it (H8),
and use spot only for small, checkpointed jobs. Inference demand follows traffic: commit to the baseline, burst
on-demand, scale down at night, and measure cost per million tokens, where batching moves cost far more than discounts
(H8 computed 64 times at batch 64).

**Follow-up chain.**

1. *What do you report?* Training: GPU-hours per model or per step. Inference: dollars per million tokens per
   service.

**Weak answer and red flags.** "Use spot for everything."

**Chapter:** [H13](../08-ai-gpu-infra/13-training-vs-inference.md).

</details>

---

### LS-06 vLLM, TensorRT-LLM, Triton, KServe: what is each, and which would you choose?

`ML platform · senior · serving stacks`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Putting names in layers.

**Strong spoken answer.** vLLM and TensorRT-LLM are LLM engines with servers: continuous batching, KV-cache
management, kernels. Triton is a general inference server for many frameworks. KServe is a Kubernetes platform whose
LLM runtime uses vLLM. My default for open-weight LLMs is vLLM: widest model support, an OpenAI-compatible API and
good metrics. I'd use TensorRT-LLM for peak throughput on a fixed model on Hopper or Blackwell, Triton when one server
hosts many model types, and KServe when the platform team wants one CRD with autoscaling and canaries.

**Follow-up chain.**

1. *Where does llm-d fit?* It packages a router and disaggregated serving around engines such as vLLM, SGLang and
   TensorRT-LLM.

**Weak answer and red flags.** Treating KServe and vLLM as competitors.

**Chapter:** [H14](../08-ai-gpu-infra/14-model-serving-stacks.md).

</details>

---

### LS-07 Why doesn't a normal Kubernetes Service load-balance LLM traffic well?

`Platform, Network · senior · routing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Why inference-aware routing exists.

**Strong spoken answer.** A Service spreads connections without knowing what each pod is doing. LLM requests vary
enormously in cost. A pod with a full KV cache or a long queue makes new requests wait, and a pod that already has a
prompt's prefix cached answers much faster. The Gateway API Inference Extension adds an InferencePool backend and an
Endpoint Picker that scores pods on KV-cache use, queue length and LoRA adapters through ext-proc, so the gateway
sends each request to the pod likely to answer soonest.

**Follow-up chain.**

1. *What if the picker fails?* With `failureMode: FailOpen` the gateway still forwards requests.

**Weak answer and red flags.** "Use least-connections."

**Chapter:** [H14](../08-ai-gpu-infra/14-model-serving-stacks.md).

</details>

---

### LS-08 Where do the AI gateway and the inference gateway sit?

`Platform · fundamental · gateways`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Separating tenancy from scheduling.

**Strong spoken answer.** The AI gateway sits at the edge. It handles identity, quotas and per-tenant limits, and
routes between self-hosted models and external providers; LiteLLM, Gloo AI Gateway and Apigee are examples. The
inference gateway sits in the cluster: Gateway API with an InferencePool backend and an Endpoint Picker that chooses
a model-server pod. Behind both, the engine batches what it receives.

**Follow-up chain.**

1. *Where do you enforce a token quota?* At the AI gateway, which sees the tenant; the engine only sees requests.

**Weak answer and red flags.** One undifferentiated "load balancer".

**Chapter:** [H14](../08-ai-gpu-infra/14-model-serving-stacks.md).

</details>

---

### LS-09 An LLM pod is restarted by Kubernetes during start-up, again and again. Why?

`SRE · fundamental · operations`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Start-up realities of model servers.

**Strong spoken answer.** Probes that assume a fast start. Even a 1 GB model took 53 seconds to become ready in my
lab, after loading weights, profiling memory, allocating the KV cache and capturing CUDA graphs, and 190 seconds when
it also downloaded the weights. A liveness probe that fires earlier kills it in a loop. Fix it with a startup probe
sized to the real start time, pre-pulled images, and cached weights with a pinned revision.

**Follow-up chain.**

1. *And readiness?* Ready only when `/health` answers, so the router never sends traffic to a loading pod.

**Weak answer and red flags.** "Increase memory."

**Chapter:** [H14](../08-ai-gpu-infra/14-model-serving-stacks.md).

</details>

---

### LS-10 What does continuous batching buy you?

`ML platform · fundamental · batching`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Engine behaviour in numbers.

**Strong spoken answer.** The engine adds and removes sequences from the running batch at every decode step, so the
GPU keeps working on many requests at once. Decode is memory-bound, so a batch shares each read of the weights. In my
lab 32 concurrent requests on vLLM got 27 to 28 times the tokens per second of one request, about 5,340 against 190,
while each request took only 10 to 15% longer. Without it, requests would queue or wait for a whole batch to finish.

**Follow-up chain.**

1. *What limits it?* KV-cache memory for the sequences in flight, and eventually compute (H15).

**Weak answer and red flags.** "It batches requests every 100 ms."

**Chapter:** [H14](../08-ai-gpu-infra/14-model-serving-stacks.md).

</details>

---

### LS-11 How much GPU memory does a model need at a given context and concurrency?

`ML platform · fundamental · sizing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The sizing formula and its inputs.

**Strong spoken answer.** Weights plus KV cache plus overhead. Weights are parameters times bytes per parameter. KV
cache per token is 2 × layers × KV heads × head dimension × bytes, and the cache needed is that times context
length times concurrency. For Qwen2.5-72B in BF16 that's 135 GiB of weights and 320 KiB per token: 16 users at 32k
context need another 160 GiB, so around five 80 GB GPUs before overheads, in practice a tensor-parallel group of 8. I
checked the formula against vLLM on a small model: it predicted the engine's own KV-cache size to about 1%.

**Follow-up chain.**

1. *How do you cut it?* Fewer KV heads (a model choice), shorter context, KV-cache or weight quantisation, more GPUs.

**Weak answer and red flags.** "Model size times two."

**Chapter:** [H15](../08-ai-gpu-infra/15-inference-performance.md).

</details>

---

### LS-12 Why does time to first token rise under load?

`SRE · senior · latency`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Prefill, decode and queueing.

**Strong spoken answer.** TTFT is queue time plus prefill time. Prefill processes the whole prompt and is
compute-bound; it competes with decode for the GPU. Once prompt tokens arrive faster than the GPU can prefill them,
requests queue, and TTFT becomes mostly queue time. In my lab with 1,175-token prompts, median TTFT stayed around
100 ms up to 64 requests per second and jumped to about 8 seconds at 128, while generated tokens per second barely
moved. Time per token degrades more gently because decode batches well.

**Follow-up chain.**

1. *What do you alert on?* Queue time and waiting requests, which lead TTFT.

**Weak answer and red flags.** "The model gets slower."

**Chapter:** [H15](../08-ai-gpu-infra/15-inference-performance.md).

</details>

---

### LS-13 What happens when the KV cache is full?

`ML platform · senior · KV cache`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Engine behaviour under memory pressure.

**Strong spoken answer.** The engine can't grow every running sequence, so it stops admitting new ones and preempts
some running requests. vLLM's V1 engine recomputes preempted requests later by default. Nothing fails; latency
stretches. In my lab a cache of 49,152 tokens received 64 requests needing about 117,000, and vLLM preempted running
requests to fit. You see it in `vllm:num_preemptions_total` and KV-cache usage. Fix it with more memory per replica,
fewer concurrent sequences, a shorter maximum context, or more replicas.

**Follow-up chain.**

1. *Why not just reject requests?* That's admission control at the router, often the better user experience at
   saturation.

**Weak answer and red flags.** "It crashes with OOM."

**Chapter:** [H15](../08-ai-gpu-infra/15-inference-performance.md).

</details>

---

### LS-14 Does quantisation always make inference faster?

`ML platform · senior · quantisation`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Evidence over slogans.

**Strong spoken answer.** No. It always saves memory, which can mean more KV cache, longer context or fewer GPUs. It
speeds up decode when weight reads dominate, which is true for large models. On a 0.5B model in my lab, FP8 cut weight
memory by 37% and gave 10% more KV cache, but served fewer tokens per second than BF16. I'd benchmark each model on
the target GPU and run a quality evaluation before switching.

**Follow-up chain.**

1. *KV-cache quantisation?* More sequences per GPU, with its own quality risk.

**Weak answer and red flags.** "INT4 is always 4x faster."

**Chapter:** [H15](../08-ai-gpu-infra/15-inference-performance.md).

</details>

---

### LS-15 What is the difference between prefill and decode, operationally?

`ML platform · fundamental · inference phases`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The two phases and what each needs.

**Strong spoken answer.** Prefill processes the prompt in one pass: many tokens at once, compute-bound, it sets TTFT
and fills the KV cache. Decode then produces one token per step for each sequence: memory-bound, it reads all weights
per step and shares that read across the batch, and it sets time per output token. Engines interleave them, and vLLM
chunks long prefills to protect decode latency. At scale they can be split onto different GPUs (prefill/decode
disaggregation) because they want different hardware balance.

**Follow-up chain.**

1. *Which do you scale for long prompts?* Prefill capacity; the TTFT knee in the lab came from prompt tokens per
   second.

**Weak answer and red flags.** Treating generation as one uniform phase.

**Chapter:** [H15](../08-ai-gpu-infra/15-inference-performance.md).

</details>

---

### LS-16 Why is GPU utilisation a bad autoscaling signal for LLM serving?

`SRE, Platform · senior · autoscaling`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing what the metric measures.

**Strong spoken answer.** `utilization.gpu` is the share of time any kernel was running. A serving engine runs a step
whenever any request is active, so the metric sits near 100% under almost any load. In my lab vLLM read 96 to 98% at
8 requests per second with two requests in flight and under 1% of the KV cache used, and 99% when the queue was
hundreds deep. It can't tell healthy from overloaded. Waiting requests can: zero at 64 requests per second, hundreds
at 128, with TTFT following. I scale on waiting requests, queue time or in-flight requests per replica.

**Follow-up chain.**

1. *What about DCGM's tensor-core activity?* Better for efficiency analysis (H18); still not a latency predictor.

**Weak answer and red flags.** "Scale at 80% GPU utilisation."

**Chapter:** [H16](../08-ai-gpu-infra/16-inference-autoscaling.md).

</details>

---

### LS-17 What dominates the cold start of an LLM replica?

`SRE · senior · cold start`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** A phase-by-phase account.

**Strong spoken answer.** It depends on what's already local. For a big model, getting the weights and the image onto
the node dominates: minutes. Once they're local, the server's own start dominates. For a small cached model my vLLM
replica took 70 to 74 seconds: about 30 seconds of process and CUDA start-up before the engine began, 10 to 12 of
torch.compile, 4 to 5 of CUDA graphs, and only about 3 to load weights. A persisted compile cache and a preset
KV-cache size brought it to 40 to 43 seconds. Eager mode started sooner but decoded 2.4 times slower per token.

**Follow-up chain.**

1. *What else?* Node provisioning if no GPU node is free, often the longest of all.

**Weak answer and red flags.** "Loading the model into memory."

**Chapter:** [H16](../08-ai-gpu-infra/16-inference-autoscaling.md).

</details>

---

### LS-18 How do you scale an LLM service from zero?

`Platform · senior · scale to zero`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Mechanism and cost.

**Strong spoken answer.** Something must notice the first request while no pod exists, and hold it. Knative's
autoscaler and activator do that for KServe; KEDA's activation phase scales from zero on a metric such as queue
length. The cost is that the first request waits the whole cold start: node, image, weights, process, compile, CUDA
graphs. That was at least 40 seconds for a cached small model in my lab. So I use scale-to-zero for batch and internal
endpoints and keep at least one warm replica for interactive ones.

**Follow-up chain.**

1. *How do you shorten it?* Warm nodes, pre-pulled images, node-local weights, persisted compile caches.

**Weak answer and red flags.** Claiming scale-from-zero is instant.

**Chapter:** [H16](../08-ai-gpu-infra/16-inference-autoscaling.md).

</details>

---

### LS-19 Traffic doubles in a minute. Why does TTFT blow up even with autoscaling?

`SRE · staff · capacity`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Reaction time against queue growth.

**Strong spoken answer.** The queue grows at arrival rate minus capacity for the whole time it takes a replica to
appear: detection, scheduling, maybe a new node, image pull, cold start. At 128 requests per second against about 70
of capacity, 58 requests per second pile up. Over a 40 to 74 second cold start that's thousands of requests (computed).
Fixes: headroom so peaks don't start from the knee, scheduled scaling ahead of known peaks, a short scale-out window on
waiting requests, faster starts, and admission control to shed load rather than queue it for minutes.

**Follow-up chain.**

1. *Shed or queue?* For interactive chat, a fast "try again" beats a 60-second TTFT.

**Weak answer and red flags.** "The HPA will handle it."

**Chapter:** [H16](../08-ai-gpu-infra/16-inference-autoscaling.md).

</details>
