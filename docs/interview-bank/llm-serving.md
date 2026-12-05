# Interview bank: LLM serving and AI platforms

Entries for Part H's platform and serving chapters (H13 to H17): training against inference platforms, serving
stacks, inference performance, autoscaling and telemetry. Answer aloud before opening each block. Tags use the format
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
