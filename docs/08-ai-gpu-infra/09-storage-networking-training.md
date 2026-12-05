# H9 Storage and networking for training

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [H1](01-gpu-fundamentals.md) (PCIe, NVLink, topology), [H6](06-scheduling-gpus.md) (gangs and
topology-aware placement).

**Progress**

- [ ] I can explain why a GPU sits idle during training and fix the input pipeline
- [ ] I can choose a checkpoint interval with a formula and the measured cost of a checkpoint
- [ ] I can describe the traffic an all-reduce creates and why the network decides training speed
- [ ] I can name the pieces of a training data path: NCCL, RDMA, GPUDirect RDMA and Storage

## Why this exists

A training job is a loop: read a batch, compute, exchange gradients with every other GPU, and now and then write a
checkpoint. The GPU is only busy during the second step. The other three are I/O, and each can leave an expensive GPU
waiting. Interviewers ask:

- Why is the GPU idle during training (data starvation)?
- How often should you checkpoint?
- What traffic pattern does all-reduce create?

This chapter measures the first two on the authoring machine's GPU with PyTorch, and measures the third with several
processes all-reducing over the loopback interface, where every byte can be counted. Multi-node NCCL, InfiniBand and
GPUDirect are covered from documentation. Lab: `labs/24-gpu/run-h9.sh`, runs 1 and 2 on 2026-12-05, 8/8 checks each.

## Mental model

```text
 storage ──► CPU workers (read, decode, augment) ──► pinned host memory ──PCIe──► GPU: forward, backward
                                                                                     │
                       gradients: all-reduce across every GPU (NVLink in a node, RDMA between nodes)
                                                                                     │
                                                         optimizer step ◄────────────┘
                                                                │ every C minutes
                                                                ▼
                                                checkpoint: GPU → CPU → storage
```

The GPU's busy fraction is its compute time divided by the step time. Anything on the step's critical path that is
not compute lowers it: input loading, the parts of gradient exchange that don't overlap, and blocking checkpoints.

## How it actually works

### Data starvation (documentation, measured)

PyTorch's DataLoader loads in the training process by default; with `num_workers` > 0 it runs that many loader
processes. `pin_memory=True` puts batches in page-locked memory, from which copies to the GPU are faster and can be
asynchronous. Each worker eventually holds a copy of the parent's Python objects, so memory grows with workers.

The lab's training step is a small CNN at batch 64 that takes about 43 ms on the GPU alone. Its dataset spends CPU
time on every sample (FFTs, a crop and a flip, standing in for decoding and augmentation). Measured, runs 1 and 2:

| DataLoader | Step time | GPU busy (GPU-only step ÷ step) | Samples/s |
|---|---|---|---|
| `num_workers=0` (in the training process) | 93, 135 ms | 47%, 32% | 685, 474 |
| `num_workers=1` | 118, 133 ms | 37%, 33% | 542, 481 |
| `num_workers=2` | 62, 70 ms | 71%, 62% | 1,041, 912 |
| `num_workers=4` | 47, 49 ms | 93%, 89% | 1,352, 1,308 |
| `num_workers=8` | 49 ms | 90%, 88% | 1,309, 1,296 |
| `num_workers=16` | 56, 60 ms | 78%, 73% | 1,141, 1,075 |
| `num_workers=16`, `pin_memory=True` | 46, 48 ms | 95%, 90% | 1,383, 1,326 |

With one loader process, the GPU waited for data two-thirds of the time. That is data starvation: a GPU reporting
33% utilisation can be the input pipeline's problem, not the model's. Four workers fed it. More was not better without
pinned memory: 16 workers without it were slower than 4 in both runs. The cause was not isolated; contention for the
host's 32 CPUs and the extra copies are the likely ones (inferred). Pinned memory recovered the loss.

Two lessons beyond the table. Measure the GPU-only step first: it is the ceiling the input pipeline must keep up
with. And the training process's own loading varied between runs (93 and 135 ms), because its CPU work competes with
everything else in the main process; dedicated workers made the result stable. At larger scale the same logic moves
to storage: shard datasets into large files, read them sequentially and in parallel, cache near the GPUs (local NVMe,
a parallel file system such as FSx for Lustre on AWS P5) and keep preprocessing off the critical path.

### Checkpoints (measured, computed)

A checkpoint saves model weights and optimizer state; Adam keeps two moments per parameter, so the state is about
three times the FP32 weights. Measured with a 3 GiB state (runs 1 and 2):

| Method | Training blocked | Write |
|---|---|---|
| `torch.save` from GPU tensors (blocking) | 3.28, 3.31 s | included |
| Copy to CPU memory (blocking), then write in a background thread | 1.21, 1.38 s | 1.95, 2.43 s, while 20+ training steps ran at 97 ms (97 ms alone) |

The asynchronous pattern is what PyTorch's Distributed Checkpoint (DCP) `async_save` does: stage the state dict in CPU
memory, then save in a separate thread (experimental in the 2.15 documentation). DCP also saves each rank's shards in
parallel and can reshard on load, so a job can restart on a different topology.

**How often?** Young's first-order approximation (1974) balances the time spent checkpointing against the work lost
to failures. The optimum interval is √(2 × δ × M), where δ is the checkpoint cost and M the mean time between
failures of the *whole job*. Computed with the measured costs:

| Job MTBF | Interval with δ = 3.3 s (blocking) | with δ = 1.2 to 1.4 s (async) | Overhead (blocking) |
|---|---|---|---|
| 1 h | 2.6 min | 1.6 to 1.7 min | 2.1% |
| 8 h | 7.2 to 7.3 min | 4.4 to 4.7 min | 0.75% |
| 24 h | 12.5 min | 7.6 to 8.1 min | 0.44% |
| 168 h | 33 min | 20 to 22 min | 0.16% |

Two levers follow. A job's MTBF is the per-node MTBF divided by the node count, so large jobs need frequent
checkpoints. Cheaper checkpoints (async, sharded, written to fast local storage first) allow more frequent ones at the
same overhead. Real checkpoints are much larger than 3 GiB: scale δ by size over the measured write rate.

### All-reduce and its traffic (documentation, measured)

Data-parallel training sums gradients across all GPUs every step: an **all-reduce**, in which every rank contributes
an array and receives the element-wise sum (NCCL documentation). It can be built from a reduce-scatter followed by an
all-gather. A ring implementation sends each rank's data around the ring twice, once to reduce and once to
distribute. NCCL's performance notes give the consequence: an all-reduce of S bytes over n ranks moves 2(n−1)/n × S
through each rank's link at best. So the time is about (S ÷ B) × 2(n−1)/n for per-rank bandwidth B, almost
independent of n. The "bus bandwidth" metric multiplies the measured S ÷ t by 2(n−1)/n to compare with link speed.

Measured: 2, 4 and 8 processes using PyTorch's gloo backend on one host, all-reducing 64 MiB, counting the bytes on
the loopback interface (runs 1 and 2):

| Ranks | Bytes per rank per all-reduce | Ring formula 2(n−1)/n × 64 MiB | Time | Bus bandwidth |
|---|---|---|---|---|
| 2 | 67,184,807 | 67,108,864 | 17.7, 18.8 ms | 3.6 to 3.8 GB/s |
| 4 | 100,792,311 | 100,663,296 | 32.1, 35.4 ms | 2.8 to 3.1 GB/s |
| 8 | 117,596,193 | 117,440,512 | 68.6, 70.7 ms | 1.7 GB/s |

The traffic matched the ring formula to 0.1%, the rest being protocol overhead. On a real cluster that means each
GPU sends and receives about twice the gradient size every step, at the same time as every other GPU, in a
synchronised burst. The slowest link sets the pace, which makes a straggler or a congested switch port a cluster-wide
slowdown (H10). Here the time grew with n because all ranks shared one host's memory and CPUs, unlike real NICs.

### The interconnect (documentation)

- **NCCL** provides collectives and point-to-point primitives between GPUs, topology-aware, within and across nodes,
  over PCIe, NVLink, InfiniBand Verbs and IP sockets. It chooses an algorithm per operation from the topology: Ring and
  Tree, CollNet variants for in-network reduction, NVLS (NVLink SHARP offload) and PAT (`NCCL_ALGO` lists them). It
  can be steered by environment variables such as `NCCL_SOCKET_IFNAME` and `NCCL_IB_HCA`, and debugged with
  `NCCL_DEBUG`.
- **RDMA** (InfiniBand or RoCE, or AWS EFA on P5 at 3,200 Gbps) lets NICs move data between hosts' memory without the
  CPU in the data path.
- **GPUDirect RDMA** gives a NIC a direct PCIe path to GPU memory. It requires, among other limits, that the two
  devices share an upstream PCIe root complex. That is why server topology and `nvidia-smi topo -m` (H1) matter.
  `NCCL_NET_GDR_LEVEL` controls how far apart they may be.
- **GPUDirect Storage** gives a direct DMA path between storage and GPU memory, avoiding a bounce buffer in CPU
  memory.

## Hands-on

```bash
bash labs/24-gpu/run-h9.sh   # NVIDIA GPU, Docker with --gpus, the PyTorch image; about 3 minutes
```

Exercises:

1. Make each sample twice as expensive (more FFTs) and find the new number of workers that keeps the GPU above 85%.
2. Run the checkpoint part with a 6 GiB state. Does the async blocking time scale with size? What would bound it?
3. All-reduce 4 MiB instead of 64 MiB. Is the bus bandwidth lower? What does that say about small gradients and
   bucketing?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| GPU utilisation low, CPU busy | Input pipeline too slow | Compare GPU-only step to real step; more workers, pinned memory, preprocessed data |
| Utilisation drops when workers are added | CPU contention, memory copies | Fewer workers with pinned memory; profile |
| Worker processes run out of memory | Each worker copies the parent's Python objects | Keep large lists out of the Dataset; numpy arrays or files |
| Training stalls every N minutes | Blocking checkpoints | Async or sharded checkpoints |
| Lost a day of work after a failure | Checkpoint interval far above √(2δM) | Recompute with the job's MTBF |
| All ranks slow, one node normal | Straggler: one slow GPU, NIC or link | Per-rank step timing; NCCL debug output (H10) |
| NCCL hangs at start | Wrong interface or blocked ports | `NCCL_SOCKET_IFNAME`, `NCCL_DEBUG=INFO` |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| More loader workers | GPU fed | CPU and memory per worker |
| Preprocess offline | Cheapest training loop | Storage, less augmentation variety |
| Async checkpoints | Short stall | CPU memory for staging; failure during write |
| Frequent checkpoints | Little lost work | Storage bandwidth and cost |
| Ring all-reduce | Bandwidth-optimal at large sizes | Latency grows with ranks; tree and in-network reduction help |
| RDMA and GPUDirect | CPU bypass, low latency | Topology constraints, specialised networking |

## Production and senior notes

- **Track GPU busy fraction per job.** It catches input starvation, slow collectives and checkpoint stalls with one
  number; investigate below 80%.
- **Size checkpoints into the schedule.** Recompute the interval when node count changes: MTBF falls with every node
  added.
- **Write checkpoints in two stages.** Write to fast local storage first, then upload, so the training stall is the
  local write or the copy to CPU.
- **Treat the network as part of the GPU.** All-reduce moves about twice the gradient size per step through every
  rank. Use rail-optimised topologies, RDMA and topology-aware placement (H6).

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Low GPU utilisation means the model is small." | In the lab it meant one loader worker: 37% busy, 93% with four. |
| "More DataLoader workers is always better." | 16 without pinned memory were slower than 4 in both runs. |
| "All-reduce traffic grows with the number of GPUs." | Per rank it approaches 2 × the gradient size; measured 1.0, 1.5 and 1.75 × S for 2, 4 and 8 ranks. |
| "Checkpoint once an hour." | The right interval depends on the job's MTBF and checkpoint cost: minutes for large jobs. |

## Interview section

### Say it out loud (about 60 seconds)

> A training step reads data, computes, all-reduces gradients and occasionally checkpoints; only compute keeps the GPU
> busy. On my GPU, a step that took 43 ms with data already on the GPU took 118 to 133 ms with one DataLoader worker,
> so the GPU was busy a third of the time. Four workers got it to about 90%. That's data starvation: fix it with
> workers, pinned memory and preprocessed shards. For checkpoints I use Young's formula: interval ≈ √(2 × cost ×
> job MTBF). A 3 GiB checkpoint blocked training 3.3 s; staging to CPU and writing in a thread blocked 1.2 s. Job
> MTBF falls with node count, so big jobs checkpoint every few minutes. All-reduce sends each rank about 2(n−1)/n
> times the gradient size: I counted the bytes on loopback and they matched the ring formula to 0.1%. That's why the
> slowest link sets the pace of the whole job.

### Fundamental

**Q1. Why is a GPU idle during training?** It waits for input (data loading on the critical path), for gradient
exchange that doesn't overlap compute, or for blocking checkpoints. Compare the GPU-only step time with the real one.

### Senior

**Q2. How often should a 512-GPU job checkpoint?** Use √(2δM) with the job's MTBF: the node MTBF divided by the node
count. With δ in seconds and a job MTBF in hours, that is minutes. Then cut δ with async and sharded checkpoints.

**Q3. What traffic does a ring all-reduce create?** Every rank sends and receives about 2(n−1)/n of the buffer per
all-reduce, in lock-step with all others. The time is bounded by the slowest per-rank bandwidth, so one degraded link
slows every GPU.

### Staff

**Q4. Design the storage and network for a 1,000-GPU training cluster.** Nodes with 8 GPUs on NVSwitch and one RDMA
NIC per GPU on a rail-optimised fabric. Topology labels for placement. Datasets as large sharded files on a parallel
file system with local NVMe caches. Checkpoints written asynchronously to local NVMe, then to object storage, at an
interval computed from measured MTBF. Monitoring of per-rank step times and NCCL bus bandwidth to catch stragglers.

## One-screen cheat sheet

| | |
|---|---|
| GPU busy | GPU-only step ÷ real step; lab: 1 worker 33 to 37%, 4 workers ~90% |
| DataLoader | `num_workers`, `pin_memory=True`, `persistent_workers`, `prefetch_factor`; `--shm-size` in Docker |
| Checkpoint cost | 3 GiB: 3.3 s blocking, 1.2 to 1.4 s with async staging (lab) |
| Interval | Young: √(2 × δ × job MTBF); job MTBF = node MTBF ÷ nodes |
| All-reduce | reduce-scatter + all-gather; 2(n−1)/n × S per rank; busbw = S/t × 2(n−1)/n |
| NCCL | Ring, Tree, CollNet, NVLS, PAT; `NCCL_DEBUG`, `NCCL_SOCKET_IFNAME`, `NCCL_IB_HCA` |
| GPUDirect | RDMA: NIC ↔ GPU memory, same PCIe root complex; Storage: storage ↔ GPU without a CPU bounce buffer |

## Self-check

1. A job's GPU is 40% busy and the loader CPU is saturated. What do you change first?
2. A 256-node job with a node MTBF of 2,000 hours and a 20-second checkpoint: how often should it checkpoint?
3. Why did all-reduce bytes per rank barely grow from 4 to 8 ranks?

<details markdown="1"><summary>Answers</summary>

1. The input pipeline: more workers (if CPUs are free), pinned memory, or preprocess offline so each sample costs
   less CPU.
2. Job MTBF ≈ 2,000 ÷ 256 ≈ 7.8 h. √(2 × 20 s × 28,125 s) ≈ 1,060 s, about 18 minutes (computed).
3. 2(n−1)/n approaches 2: 1.5 × S at 4 ranks and 1.75 × S at 8.

</details>

## Sources

- PyTorch 2.15: `torch.utils.data` (DataLoader, multi-process loading, memory pinning).
  <https://docs.pytorch.org/docs/2.15/data.html>
- PyTorch 2.15: Distributed Checkpoint (`async_save`, resharding). <https://docs.pytorch.org/docs/2.15/distributed.checkpoint.html>
- NVIDIA NCCL 2.32 documentation: overview, collective operations, environment variables (`NCCL_ALGO`,
  `NCCL_NET_GDR_LEVEL`, `NCCL_SOCKET_IFNAME`, `NCCL_IB_HCA`, `NCCL_DEBUG`), troubleshooting.
  <https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/overview.html>
- NVIDIA nccl-tests: Performance reported by NCCL tests (algorithm and bus bandwidth).
  <https://github.com/NVIDIA/nccl-tests/blob/master/doc/PERFORMANCE.md>
- NVIDIA: GPUDirect RDMA. <https://docs.nvidia.com/cuda/gpudirect-rdma/index.html>
- NVIDIA: GPUDirect Storage Overview Guide. <https://docs.nvidia.com/gpudirect-storage/overview-guide/index.html>
- AWS: Amazon EC2 P5 instances (EFA, FSx for Lustre). <https://aws.amazon.com/ec2/instance-types/p5/>
- J. W. Young, "A first order approximation to the optimum checkpoint interval", Communications of the ACM 17(9),
  1974. <https://doi.org/10.1145/361147.361115>
- Handbook lab: `labs/24-gpu/run-h9.sh` and `h9_train.py`, runs 1 and 2 on 2026-12-05 (RTX 4070 Laptop GPU, PyTorch
  2.15 image).
