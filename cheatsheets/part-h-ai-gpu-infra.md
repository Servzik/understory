# Part H cheat sheet: AI and GPU infrastructure

Sections are added as each Part H chapter is written. Written so far: H1 to H21 (Part H complete). Figures marked measured come from one
GeForce RTX 4070 Laptop GPU (`labs/24-gpu`); data-centre figures are from NVIDIA's documentation.

## H1 GPU fundamentals

**The 60-second version.** Time = max(bytes / bandwidth, FLOPs / compute). Decode reads every weight once per step
for one token per sequence (about 1 FLOP/B), far below a GPU's ops:byte ratio, so it is memory-bound: ceiling =
bandwidth / bytes per step. Batching is nearly free until the batch reaches the ops:byte ratio. NVLink (900 GB/s per
H100) against PCIe (64 GB/s per direction, Gen 5) decides whether tensor parallelism is practical; topology (PIX,
PHB, SYS) and NUMA decide which paths are fast.

| | |
|---|---|
| ops:byte (dense FP16) | lab card ~150 (measured) · H100 SXM ~295 · H200 ~206 (computed) |
| Lab roofline | batch 1-128 flat at ~0.55 ms (0.7% of compute at batch 1) · knee 128 to 256 |
| Lab decode (3 GiB) | batch 1: 75.8 tok/s = 97% of bound · batch 64: 63x for +2% step time |
| H100 SXM | HBM3 3.35 TB/s · NVLink 900 GB/s · PCIe Gen 5 128 GB/s total · FP16 1,979 "with sparsity" |
| H200 | 141 GB HBM3e, 4.8 TB/s, same compute |
| Lab PCIe | Gen 4 x8: 12.2 to 13.2 GB/s pinned, ~19x below device memory |
| topo -m | NV# > PIX > PXB > PHB > NODE > SYS; not supported on WSL |
| Levers for decode | batch, quantise, more bandwidth |

## H2 The software stack: driver, CUDA, container toolkit

**The 60-second version.** The image ships the CUDA runtime, not the driver. At start the toolkit injects device
nodes and the host driver's user-space libraries, via a prestart hook reading `NVIDIA_*` variables or via a CDI spec.
A newer driver runs older runtimes; an older driver needs the same major version and SASS, or the forward-compat
package on data-centre GPUs.

| | |
|---|---|
| Image | app, framework, CUDA libs, libcudart |
| Injected | device nodes, libcuda.so.1, NVML, PTX JIT, nvidia-smi, ldcache |
| Legacy | runtime -> prestart hook -> nvidia-container-cli; VISIBLE_DEVICES, DRIVER_CAPABILITIES, REQUIRE_* |
| CDI | `nvidia-ctk cdi generate` -> `/var/run/cdi/nvidia.yaml`; `--device nvidia.com/gpu=all` |
| Lab (WSL) | /dev/dxg + 143 mounts + 2 hooks; --gpus = CDI = --runtime nvidia; REQUIRE not applied |
| Min drivers | 13.x >= 580 · 12.x >= 525 · 11.x >= 450 |
| Errors | no/old driver: cudaErrorInsufficientDriver · new PTX: CUDA_ERROR_UNSUPPORTED_PTX_VERSION |

## H3 GPUs in Kubernetes: device plugins and the GPU Operator

**The 60-second version.** Kubernetes counts an extended resource. A device plugin registers it with the kubelet and
streams devices with health; the scheduler subtracts integers; on the node the kubelet calls the plugin's `Allocate`,
whose answer the runtime applies. The GPU Operator runs the whole node stack as pods.

| | |
|---|---|
| Rules | integer; limits; requests = limits; no overcommit |
| Plugin API | Register on kubelet.sock; ListAndWatch; Allocate (env, mounts, devices, CDI names) |
| Unhealthy | allocatable down, capacity same, running pod keeps device; `allocatedResourcesStatus` |
| Lab | plugin ready → allocatable ~7 s; pending pod bound ~8 s; GPU-only pod is BestEffort |
| NVIDIA plugin | DEVICE_LIST_STRATEGY envvar (default) / volume-mounts / cdi-*; FAIL_ON_INIT_ERROR=true |
| Operator | operator, NFD, driver, toolkit, device plugin, GFD, DCGM exporter, validators, MIG Manager |
| Pending | Insufficient · untolerated taint · selector mismatch · fragmentation |

## H4 Dynamic Resource Allocation

**The 60-second version.** Drivers publish devices with attributes in ResourceSlices; claims ask for devices with CEL,
counts and constraints; the scheduler picks devices and node together; the kubelet has the driver prepare them via
CDI. Core stable since v1.35; no preemption for DRA devices.

| | |
|---|---|
| Kinds | ResourceSlice · DeviceClass · ResourceClaim / Template · DeviceTaintRule |
| Express | CEL on attributes/capacity · matchAttribute (NUMA) · firstAvailable · shared claims · partitions · capacity shares · admin access |
| Stable | core (1.35); prioritized list, admin access (1.36); extended resource mapping, device taints (1.37) |
| Limit | no preemption (measured) |
| Migration | DeviceClass `extendedResourceName: nvidia.com/gpu`, pool by pool |
| Pending | `cannot allocate all claims` · CEL `no such key` · `DRA driver ... is not registered` |

## H5 Sharing GPUs: time-slicing, MIG, MPS, vGPU

**The 60-second version.** Time-slicing gives turns on the whole GPU and isolates nothing; MPS runs clients
concurrently with per-client limits but shared fault fate; MIG partitions data-centre GPUs in hardware; vGPU shares
between VMs. Replicas are a density cap, not a share.

| | |
|---|---|
| Time-slicing | `replicas: N`; `-SHARED` product label; `failRequestsGreaterThanOne`; no memory or fault isolation (docs) |
| Lab | 2 procs 2.5x each, 80% throughput; neighbour 6 GiB → writes ~4x slower; 2 replicas = 1 replica's time |
| MPS | thread % and memory limits; fatal fault hits all clients; Linux; experimental in device plugin |
| MIG | Ampere+ data centre; H100 80GB 1g.10gb ×7 … 7g.80gb; strategy single/mixed; `nvidia.com/mig.config` |
| Choose | bursty trusted → time-slice; underused one team → MPS; tenants/SLO → MIG; VMs → vGPU; full → don't share |

## H6 Scheduling GPUs: bin-packing, topology, gang scheduling

**The 60-second version.** The default scheduler spreads pods one at a time: GPUs fragment and jobs get half-placed.
Bin-pack GPU pools with MostAllocated; gang-schedule training (native PodGroups in v1.37 beta, or Kueue/Volcano);
constrain gangs to topology domains; align NUMA with the Topology Manager.

| | |
|---|---|
| Spread vs pack | 4/4/4/4 → 8-GPU pod Pending; MostAllocated profile → 8/8, it runs (measured) |
| Deadlock | two whole-cluster jobs, no gang → 4/8 each |
| Gang | PodGroup `gang.minCount`; pod `schedulingGroup.podGroupName`; `GenericWorkload` gate |
| Topology | PodGroup `schedulingConstraints.topology` (alpha); refuses gangs too big for a domain |
| Node | Topology Manager: best-effort / restricted / single-numa-node |

## H7 Simulated GPU nodes

**The 60-second version.** KWOK fakes nodes by writing their status; a mock device plugin fakes devices behind a real
kubelet. Both test everything Kubernetes does with a GPU resource and nothing the GPU does.

| | |
|---|---|
| KWOK | Node with `nvidia.com/gpu` in status; 128 nodes in 1 s; 1,000 pods in 50 s (measured) |
| Mock plugin | real Allocate, fake devices: pod gets IDs, CUDA says no driver (measured) |
| Shows | scheduling, quotas, controllers, fragmentation at scale |
| Hides | performance, drivers, XIDs, NCCL, NUMA, capacity |

## H8 Cloud GPU infrastructure: instances, capacity, cost

**The 60-second version.** Capacity is bought four ways (on-demand, reservations, blocks, spot). Cost per token is
price per GPU-hour over tokens per hour; batching moves it far more than discounts. Spot pays for small or
checkpointed work, not large synchronous training.

| | |
|---|---|
| Fetched 2026-12-05 | Azure 8xH100 per GPU-h: $12.29 / $7.87 (1y) / $5.40 (3y) / $2.27 spot; AWS P5 block $5.97 |
| $/M tokens | $/GPU-h x GPUs / (tok/s x 3,600) x 10^6 |
| Bound | tok/s <= batch x bandwidth / model bytes |
| Example | 8B FP16 H100: $7.92/M at batch 1, $0.12/M at batch 64 (computed) |
| Spot | AWS 2 min, Azure <= 30 s notice; break-even shrinks with node count |

## H9 Storage and networking for training

**The 60-second version.** Only compute keeps the GPU busy; input, gradient exchange and checkpoints steal from it.
Feed the GPU with workers and pinned memory, checkpoint at sqrt(2 x cost x job MTBF) asynchronously, and give every
rank bandwidth for 2(n-1)/n of the gradients per step.

| | |
|---|---|
| Starvation | GPU-only 43 ms vs 118-133 ms with 1 worker; ~90% busy with 4 (lab) |
| Checkpoint | 3 GiB: 3.3 s blocking, 1.2-1.4 s staged async (lab); Young sqrt(2 d M) |
| All-reduce | 2(n-1)/n x S per rank, measured within 0.1% |
| Path | NCCL (Ring/Tree/NVLS/PAT), RDMA/EFA, GPUDirect RDMA (same root complex), GPUDirect Storage |

## H10 GPU failures and node remediation

**The 60-second version.** Xids (kernel log) map to actions in NVIDIA's catalog; memory errors are handled by row
remapping and containment, RMA by the field diagnostic; throttle reasons and per-rank compute find slow GPUs; drains
wait for the job through a PDB.

| | |
|---|---|
| App Xids | 13, 31 restart app; 43 ignore; 45 aborted |
| Memory | 48 DBE; 63 remap (reset later); 64 remap failed; 94 contained; 95 uncontained (reset) |
| Hardware | 79 off the bus; 74 NVLink; 119/120 GSP |
| Throttle | clocks_event_reasons; lab: sw_power_cap 100% under load |
| Straggler | per-rank compute / least wait (lab) |
| Drain | cordon, PDB holds (measured), checkpoint, relax, drain, reset, DCGM, uncordon |

## H11 Kueue in depth

**The 60-second version.** Kueue holds jobs suspended in queues and admits whole workloads against ClusterQueue
quotas, borrowing idle quota in a cohort and reclaiming it by preemption; kube-scheduler still places pods.

| | |
|---|---|
| Flow | queue-name label → suspended → Workload → admitted → unsuspend + flavor node labels |
| Quota | nominalQuota, borrowingLimit, lendingLimit, cohortName |
| Preemption | reclaimWithinCohort, borrowWithinCohort, withinClusterQueue; reasons InCohortReclamation, InClusterQueue |
| Lab | admit 0.8 s; borrow 8; reclaim < 2 s; whole-cluster pair → one runs, other 0 pods; waitForPodsReady 40 s |
| Capacity | quota <= capacity, waitForPodsReady, ProvisioningRequest check |

## H12 Kueue vs Volcano vs YuniKorn vs Run:ai; tenancy and chargeback

**The 60-second version.** Kueue admits whole jobs and keeps kube-scheduler; Volcano, YuniKorn and Run:ai bring
their own schedulers. Default to Kueue; flip for scheduler-level gangs, YARN-style queues or a product. Share GPUs
with guaranteed quota plus a weighted shared pool, and bill allocated GPU-hours.

| | |
|---|---|
| Gang wait | Kueue: 0 pods; Volcano: 8 Pending pods, PodGroup Inqueue (measured) |
| Volcano Queue | guarantee, deserved, weight, capability, reclaimable, priority |
| Run:ai | deserved quota, over-quota weight, limit, rank; KAI Scheduler open source |
| Fair sharing | 1/1/2 → 4/4/8 of 16, InCohortFairSharing (measured) |
| Chargeback | allocated GPU-hours from queue usage; idle reported separately |

## H13 Training vs inference platform design

**The 60-second version.** Training is a long synchronous gang optimised for goodput; inference is independent
requests optimised for latency and cost per token. Separate pools for node shapes, scaling, disruption and blast
radius; co-locate only preemptible batch inference.

| | |
|---|---|
| Sharing (measured) | light inference: p99 unchanged, training -8%; heavy: p50 x1.6, training -37% |
| Training SLIs | goodput, queue wait, restart time, work lost, NCCL bandwidth |
| Inference SLIs | TTFT, time per token, errors, availability, $/M tokens |

## H14 Model serving stacks

**The 60-second version.** Put names in layers: AI gateway, inference gateway (InferencePool + Endpoint Picker),
platform (KServe, llm-d), engine (vLLM, SGLang, TensorRT-LLM; Triton for many frameworks). Default to vLLM behind the
Inference Extension.

| | |
|---|---|
| Lab (vLLM, 0.5B, 8 GB) | ready 53 s; KV cache 237,568 tokens; TTFT 14-36 ms; 5.0 ms/token; 32 concurrent x28 tokens/s |
| Routing | EPP scores pods by KV-cache use, queue, LoRA; ext-proc |
| Choose | vLLM default; TRT-LLM peak NVIDIA; Triton multi-framework; KServe CRD platform; llm-d/Dynamo distributed |

## H15 Inference performance: batching, KV cache, quantisation, sizing

**The 60-second version.** Memory = weights + KV cache (2 x layers x KV heads x head dim x bytes, per token, times
context and concurrency) + overhead. TTFT = queue + prefill; past prefill capacity it is queue. Full KV cache means
preemption. Quantise where weights dominate, and measure.

| | |
|---|---|
| KV check | formula within ~1% of vLLM's 237,568 tokens (measured) |
| 72B | 320 KiB/token; 32k x 16 users = 160 GiB KV (computed) |
| TTFT knee | ~100 ms up to 64 req/s; ~8 s queueing at 128 (measured) |
| KV full | preempt + recompute; 20 preemptions (measured) |
| FP8 (0.5B) | -37% weights, +10% KV, but slower (measured) |

## H16 Inference autoscaling and cold start

**The 60-second version.** Scale on waiting requests or concurrency, never GPU utilisation (near 100% at any load).
Cold start is process start, compile and graphs once weights are local; persist caches, keep warm replicas, and
reserve scale-to-zero for non-interactive work.

| | |
|---|---|
| GPU util | 96-98% at 8 req/s, 99% overloaded (measured) |
| Waiting | 0 at 64 req/s, hundreds at 128 (measured) |
| Cold start | default 70-74 s; compile cache 48-51 s; + KV preset 40-43 s; eager 2.4x slower per token |
| Wiring | KEDA Prometheus scaler; Knative/KServe KPA |

## H17 LLM inference telemetry

**The 60-second version.** Two latency SLOs for streaming, first token and smoothness, as bucket ratios per model;
saturation is waiting requests and queue time. Histogram quantiles interpolate: a queue that was always empty showed
a p50 of 150 ms.

| | |
|---|---|
| SLIs | TTFT, inter-token, success; queue time; tokens/s |
| SLO | 99% TTFT <= 0.5 s; 99% gaps <= 0.05 s (bucket bounds) |
| Normal (measured) | TTFT p50 27 ms; gaps 5 ms; waiting 0; 100% good |
| Overload (measured) | TTFT p50 16-19 s; gaps 75-78 ms; waiting 2,300+; 4-5% good, burn ~95x |
| Traps | quantile interpolation; thresholds off bucket bounds; increase() extrapolation; server vs client |

## H18 GPU and node signals: DCGM

**The 60-second version.** GPU utilisation is time with any kernel running, not how much of the GPU is used. Pair it
with job throughput, power, memory utilisation and clock events, and on data-centre GPUs SM active, occupancy and
tensor active.

| | |
|---|---|
| Measured | one-SM kernel util 0.95, 1/46 of the work, 29 W vs 79 W |
| Memory util | bandwidth activity: copy 1.00, matmul 0.29 |
| Capping | power_cap event 100% in matmul; SM ~15% lower |
| Health | POWER WARN at the cap is MONITOR, not a fault |
| Exporter | 30 s default interval; profiling fields need data-centre GPUs; names changed in 4.x |

## H19 Distributed training: DDP and torchrun

**The 60-second version.** Forward and backward are local; gradients are all-reduced in buckets; everyone applies the same update. The all-reduce
is a meeting: one missing rank stops all. `torchrun` starts ranks and restarts the group on an exit, nothing more.

| | |
|---|---|
| Timeouts | NCCL 10 min, others 30 min |
| Healthy-machine hangs | unequal batches · different collectives · a rank elsewhere |
| Tools | `TORCH_DISTRIBUTED_DEBUG=DETAIL`; `join()`; `set_epoch` |

## H20 Worker failure and recovery

**The 60-second version.** The suspect is the rank that is not in the collective; the victims log the errors. Save evidence, then restart from
the newest valid checkpoint. Stop if the same step fails twice.

| | |
|---|---|
| Noticed (measured) | crash: at once · frozen or stuck: at the timeout · watchdog: 5 s |
| SIGTERM | a frozen process ignores it: 30 s more before SIGKILL |
| Heartbeat | rank, step, phase, time |
| Checkpoint | weights, optimiser, step, data position; temporary name, rename, checksum |
| Restart test | gloo defaults 0/10; separate store per attempt 10/10 (2.15.0) |

## H21 Training SLOs and LoRA

**The 60-second version.** Count only jobs whose result was in your hands, split by size, and let unknown count against you. LoRA shrinks
checkpoints and gradients, not the pass through the base model.

| | |
|---|---|
| Same records (simulated) | naive 77.4% · platform 99.98% |
| SLIs | API, scheduling latency, completion, recovery time, checkpoint age, goodput |
| User or platform? | same step on another node · neighbours hit at the same time |
| LoRA (measured) | 4% of parameters, checkpoint 24x smaller |
