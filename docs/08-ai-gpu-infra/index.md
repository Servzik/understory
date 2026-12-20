# Part H: AI and GPU Infrastructure

GPUs, scheduling, distributed training and serving models in production.

Priorities: **P0** comes up in most loops, so read those first; **P1** sets a candidate apart; **P2** is depth for specialist roles.

| Id | Chapter | Priority |
|---|---|---|
| H1 | [GPU fundamentals](01-gpu-fundamentals.md) | P2 |
| H2 | [The software stack: driver, CUDA, container toolkit](02-software-stack.md) | P2 |
| H3 | [GPUs in Kubernetes: device plugins and the GPU Operator](03-gpus-in-kubernetes.md) | P2 |
| H4 | [Dynamic Resource Allocation](04-dynamic-resource-allocation.md) | P2 |
| H5 | [Sharing GPUs: time-slicing, MIG, MPS, vGPU](05-sharing-gpus.md) | P2 |
| H6 | [Scheduling GPUs: bin-packing, topology, gang scheduling](06-scheduling-gpus.md) | P2 |
| H7 | [Simulated GPU nodes](07-simulated-gpu-nodes.md) | P2 |
| H8 | [Cloud GPU infrastructure: instances, capacity, cost](08-cloud-gpu-infrastructure.md) | P2 |
| H9 | [Storage and networking for training](09-storage-networking-training.md) | P2 |
| H10 | [GPU failures and node remediation](10-gpu-failures-remediation.md) | P2 |
| H11 | [Kueue in depth](11-kueue.md) | P2 |
| H12 | [Kueue vs Volcano vs YuniKorn vs Run:ai; tenancy and chargeback](12-batch-systems-chargeback.md) | P2 |
| H13 | [Training vs inference platform design](13-training-vs-inference.md) | P2 |
| H14 | [Model serving stacks](14-model-serving-stacks.md) | P2 |
| H15 | [Inference performance: batching, KV cache, quantisation, sizing](15-inference-performance.md) | P2 |
| H16 | [Inference autoscaling and cold start](16-inference-autoscaling.md) | P2 |
| H17 | [LLM inference telemetry](17-llm-inference-telemetry.md) | P2 |
| H18 | [GPU and node signals: DCGM](18-gpu-node-signals-dcgm.md) | P2 |
| H19 | [Distributed training: DDP, process groups and torchrun](19-distributed-training.md) | P2 |
| H20 | [One worker stops: hangs, diagnosis and checkpoint recovery](20-worker-failure-recovery.md) | P2 |
| H21 | [Training platform SLOs, observability and LoRA fine-tuning jobs](21-training-slos-fine-tuning.md) | P2 |
