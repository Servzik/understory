# H1 GPU fundamentals

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** none for the hardware. [K6](../11-system-design/06-gpu-cloud.md) (a GPU cloud for ML teams) is
the platform view this part builds towards.

**Progress**

- [ ] I can name the parts of a GPU that set its speed: SMs, tensor cores, L2, HBM or GDDR, PCIe, NVLink
- [ ] I can decide whether an operation is memory-bound or compute-bound from its arithmetic intensity
- [ ] I can explain why LLM decoding is bound by memory bandwidth and estimate its upper bound
- [ ] I can say what NVLink and NVSwitch buy, and why topology (PCIe switches, NUMA) matters

## Why this exists

Interviewers for GPU platform roles ask three things here:

- Why is LLM inference often memory-bandwidth bound?
- What does NVLink buy?
- Why does topology matter?

The answers depend on one ratio, compute per byte of memory traffic, and on where the bytes have to travel.

This chapter measures that ratio on a real GPU: the authoring machine's GeForce RTX 4070 Laptop GPU, reached from
Docker Desktop with `--gpus all`. Data-centre figures (H100, H200, NVLink) come from NVIDIA's documentation and are
labelled. Lab: `labs/24-gpu/run-h1.sh`, runs 1 and 2 on 2026-12-05.

## Mental model

```text
 host CPU + DRAM ── PCIe ───────────────────────────────┐
                    (here: Gen 4 x8, 12.6 GB/s measured) │
                                                         ▼
 ┌─────────────────────────────── GPU ───────────────────────────────┐
 │ SMs (36 here, 132 on H100 SXM): CUDA cores + tensor cores         │
 │   │                                                               │
 │ L2 cache (32 MiB here, 50 MB on H100 SXM)                         │
 │   │                                                               │
 │ DRAM: GDDR6, 253 GB/s peak here; HBM3, 3.35 TB/s on H100 SXM      │
 └──────────── NVLink / NVSwitch to other GPUs (900 GB/s per H100) ──┘

 time of an operation ≈ max(bytes moved / memory bandwidth, FLOPs / compute rate)
 arithmetic intensity = FLOPs / bytes        ops:byte ratio of the GPU = compute rate / bandwidth
 intensity below the GPU's ratio -> memory-bound; above it -> compute-bound
```

## How it actually works

### The parts (documentation)

**Streaming multiprocessors (SMs).** NVIDIA's GPU Performance Background guide describes a GPU as a set of SMs, an
on-chip L2 cache and high-bandwidth DRAM. SMs execute the instructions; data travels from DRAM through L2.

- A kernel's threads are grouped into blocks, and each block runs on one SM.
- A GPU hides latency by switching between many threads, so it needs far more threads than it has cores.
- The guide's rule of thumb for enough parallelism: at least about four times as many thread blocks as SMs, each of a
  few hundred threads.

Figures for this card and an H100:

- This card has 36 SMs, measured. The product page lists 4,608 CUDA cores, which is 128 per SM (computed).
- The H100 SXM5 has 132 SMs and a 50 MB L2, according to NVIDIA's Hopper architecture post.

**Tensor cores.** Tensor cores are units for matrix multiply-accumulate on small blocks. They were introduced with
Volta.

- They take lower-precision inputs (FP16, BF16, FP8, INT8) and can accumulate in higher precision.
- Work that is not a matrix block, such as an elementwise add, runs on the ordinary CUDA cores.

**Memory.**

- Data-centre GPUs use HBM: stacks of DRAM beside the GPU die on a very wide interface. The H100 SXM5 has five HBM3
  stacks and ten 512-bit memory controllers (Hopper post).
- Consumer cards use GDDR on a narrower, faster-clocked bus.
- The CUDA Best Practices Guide computes theoretical bandwidth as memory clock × bus width in bytes × 2 (double data
  rate).
- For this card, the CUDA device attributes give 7,901 MHz and 128 bits, which is 252.8 GB/s (measured attributes,
  computed result).
- The same guide defines effective bandwidth as bytes read plus bytes written, divided by time. The lab uses that
  definition.

**The roofline.** The background guide models a function's time as the larger of its memory time and its math time.
It compares two ratios:

- the algorithm's **arithmetic intensity**: operations per byte accessed;
- the processor's **ops:byte ratio**: math bandwidth divided by memory bandwidth.

If the intensity is below the ratio, the function is memory-limited. If it is above, the function is math-limited. If
there is too little parallelism to fill the GPU, latency is the limit instead.

The guide's own examples, on a V100:

- a linear layer at batch 512 has about 315 FLOP/B, so it is limited by arithmetic;
- the same layer at batch 1 has 1 FLOP/B, so it is limited by memory;
- ReLU and layer normalisation are memory-limited.

The ops:byte ratio of a few GPUs, dense FP16 on tensor cores:

| GPU | Dense FP16 tensor | Memory bandwidth | ops:byte | Source |
|---|---|---|---|---|
| GeForce RTX 4070 Laptop GPU | 36.9 to 37.1 TFLOPS (an 8192³ matmul) | 245 GB/s read (253 peak) | about 150 | measured |
| V100 | 125 TFLOPS | about 900 GB/s | 40 to 139 (on-chip or off-chip data) | NVIDIA guide |
| H100 SXM | about 989 TFLOPS (1,979 "with sparsity", halved) | 3.35 TB/s | about 295 | datasheet, computed |
| H200 SXM | about 989 TFLOPS (same footnote) | 4.8 TB/s | about 206 | datasheet, computed |

!!! warning "Read the footnote"
    The H100 and H200 tables list FP16 tensor throughput with a footnote: with sparsity. That is structured
    sparsity, which needs specially pruned weights. The dense figure most models get is half.

    The laptop page lists "AI TOPS" (321 for this card), and that table does not say which precision it counts.
    Compare like with like: the measured dense FP16 matmul here is 37 TFLOPS.

### Measured: from matrix-vector to matrix-matrix

What the lab measured on the GeForce RTX 4070 Laptop GPU (driver 621.47, PyTorch 2.15.0 with CUDA 13.4):

| Measurement | Run 1 | Run 2 |
|---|---|---|
| Copy bandwidth (read + write) | 227.5 GB/s (90% of 252.8) | 227.5 GB/s |
| Read bandwidth (a sum over 1 GiB) | 245.9 GB/s (97%) | 245.3 GB/s |
| FP16 matmul 8192³ | 37.1 TFLOPS | 36.9 TFLOPS |
| FP32 matmul 4096³ (PyTorch default: no TF32) | 9.5 TFLOPS | 9.8 TFLOPS |
| PCIe host to device, pinned | 12.6 GB/s | 12.6 GB/s |
| PCIe device to host, pinned | 13.2 GB/s | 12.2 GB/s |

FP16 on tensor cores ran 3.8 to 3.9 times faster than FP32 on CUDA cores. PyTorch's default in this image was
`allow_tf32 False` with matmul precision `highest`, so FP32 did not use tensor cores.

The sweep runs `y = x @ W` with `W` a fixed 8192 × 8192 FP16 matrix (128 MiB, four times the L2) and `x` a batch of
rows. One row is the shape of a decode step, which processes one token per sequence. The FLOPs are 2·batch·8192². The
bytes are mostly `W`, read once whatever the batch. So the arithmetic intensity is about the batch size. Run 2:

| Batch | Time | TFLOPS | Weights streamed at | FLOP/B |
|---|---|---|---|---|
| 1 | 0.553 ms | 0.24 | 242.8 GB/s | 1 |
| 8 | 0.553 ms | 1.94 | 243.2 GB/s | 8 |
| 32 | 0.564 ms | 7.62 | 240.0 GB/s | 32 |
| 128 | 0.580 ms | 29.64 | 238.8 GB/s | 124 |
| 256 | 0.938 ms | 36.65 | 152.1 GB/s | 241 |
| 1024 | 3.973 ms | 34.60 | 42.2 GB/s | 819 |

Up to batch 128 the time hardly moves: the GPU is reading `W` at close to its read bandwidth, and the extra rows are
almost free. The knee is between 128 and 256, near the ops:byte ratio of about 150. After it, time grows with the
batch and throughput flattens at the matmul rate.

At batch 1 the GPU reached 0.24 TFLOPS, 0.7% of what it can compute. Run 1's batches 1 to 8 streamed at 207 GB/s
(84% of read bandwidth), against 243 in run 2. That is run-to-run variation on a laptop GPU whose clocks move. The
script reports it and does not hide it.

### Why LLM decoding is memory-bandwidth bound

NVIDIA's inference post makes the distinction:

- **Prefill** processes the prompt's tokens in parallel. It is matrix-matrix work.
- **Decode** generates one token at a time per sequence. It is matrix-vector work, and moving weights, keys and values
  from memory dominates its time.

Each decode step applies every layer to the newest token of each sequence in the batch, so it reads every weight once.

The lab simulates that: 24 of the 8192 × 8192 layers (3.00 GiB of FP16 weights) applied in sequence, without
attention or a KV cache.

| Batch | Step time (runs 1 and 2) | Tokens per second | Weights read at |
|---|---|---|---|
| 1 | 13.18 to 13.20 ms | 75.8 | 244 GB/s |
| 8 | 13.21 to 13.22 ms | 605 to 606 | 244 GB/s |
| 64 | 13.44 to 13.46 ms | 4,756 to 4,762 | 240 GB/s |
| 128 | 13.96 to 14.16 ms | 9,039 to 9,171 | 228 to 231 GB/s |
| 256 | 26.99 to 27.29 ms | 9,381 to 9,486 | 118 to 119 GB/s |

What the table shows:

- **The bound holds.** At batch 1 the GPU produced 75.8 tokens per second. Theoretical bandwidth divided by weight
  bytes gives 78.5, so that is 97% of the bound.
- **Batching is nearly free.** At batch 64 it produced 63 times as many tokens per second, for 2% more time per step.
- **Batching stops paying at the knee.** Past batch 128 the step time doubled, and tokens per second barely rose.

The same arithmetic for data-centre GPUs (computed, ignoring the KV cache and every overhead, so a ceiling):

- A model with 8 billion parameters in FP16 has 16 GB of weights.
- One sequence decoding alone on an H100 SXM (3.35 TB/s) can reach at most about 209 tokens per second.
- On an H200 (4.8 TB/s, the same compute) it can reach about 300.
- That model does not fit in this card's 8 GB. Quantised to 4 bits (about 4 GB), its ceiling here would be about 63.

That gives the three levers on decode cost:

- **More sequences per weight read:** batching, which serving engines do continuously (H15).
- **Fewer bytes per weight:** quantisation, FP8 or INT4.
- **More bandwidth:** H200 over H100, a gain on bandwidth alone.

The KV cache adds bytes read per sequence, so long contexts push the knee further out (H15).

### PCIe, NVLink and NVSwitch

PCIe on this machine (measured):

- `nvidia-smi` inside the container reports the link at Gen 4 x8, current and maximum.
- Pinned copies ran at 12.2 to 13.2 GB/s.
- NVIDIA's Hopper post gives PCIe Gen 4 x16 as 32 GB/s per direction, so x8 is 16 GB/s nominal. The lab reached 76 to
  83% of that (computed).
- That is about 19 times slower than the card's own memory.
- Loading the lab's 3 GiB of weights over it takes about 0.26 s (computed).

PCIe and NVLink on an H100 (documentation):

- PCIe Gen 5 gives 128 GB/s total, 64 in each direction.
- Fourth-generation NVLink gives 900 GB/s per GPU, which NVIDIA describes as seven times PCIe Gen 5.
- HBM3 gives 3.35 TB/s.

NVLink generations (NVIDIA's NVLink page):

| NVLink | Bandwidth per GPU | Links per GPU | Platform | NVLink domain |
|---|---|---|---|---|
| 4th generation | 900 GB/s | 18 | Hopper | 8 |
| 5th generation | 1,800 GB/s | 18 | Blackwell | 8 or 72 |
| 6th generation | 3,000 GB/s | 36 | Vera Rubin | 8 or 72 |

**What NVLink buys.** When a model is split across GPUs, the GPUs exchange data during every step.

- Tensor parallelism splits each layer, then combines partial results with an all-reduce, layer by layer.
- Over PCIe those exchanges cross a link 19 times (here) to 52 times (H100, computed) slower than the GPU's memory, and often pass through the CPU.
- NVLink makes them a fraction of a GPU's memory speed instead of a small fraction.

**What NVSwitch adds.** NVLink Switch chips connect every GPU in a domain to every other at full NVLink speed: 8 GPUs
in a server, 72 in an NVL72 rack. The switches also reduce data in the network (SHARP), so an all-reduce does not
have to bounce between GPUs.

Without NVLink, the realistic choices are:

- models that fit on one GPU;
- pipeline parallelism, which exchanges less often;
- data parallelism with infrequent gradient exchange.

### Topology and NUMA

`nvidia-smi topo -m` prints a matrix of the paths between GPUs and NICs, with the CPU and NUMA affinity of each GPU.
The man page's legend, from best to worst:

| Code | Path |
|---|---|
| `NV#` | a bonded set of # NVLinks |
| `PIX` | through a single PCIe switch |
| `PXB` | through several PCIe switches, not the host bridge |
| `PHB` | through a PCIe host bridge (typically the CPU) |
| `NODE` | between host bridges within one NUMA node |
| `SYS` | across the CPU interconnect between NUMA nodes (QPI/UPI) |

The same words control NCCL. `NCCL_P2P_LEVEL` sets the furthest path at which NCCL still uses direct GPU-to-GPU
transfers, from `NVL` and `PIX` to `SYS`.

GPUDirect RDMA, the path from a NIC straight into GPU memory, needs the GPU and the NIC to share an upstream PCIe root
complex. Its documentation ranks the paths:

- PCIe switches only: best.
- Through the CPU: works but slower.
- Across QPI/UPI: may perform very badly or not work reliably.

What this means for a server:

- Pair each GPU with the NIC under the same PCIe switch.
- Run each GPU's data-loading processes and pinned buffers on that GPU's NUMA node.
- Expect a job whose GPUs sit on different sockets, or are connected only by `SYS` paths, to scale worse than the GPU
  count suggests.

Kubernetes has a placement layer for this: the kubelet's Topology Manager, covered in H6.

This machine cannot show any of it. It has one GPU, and `nvidia-smi topo -m` inside the container printed "nvidia-smi
topo is not supported on WSL." and exited with status 3 (measured, both runs). The man page says the same: Linux and
Windows, not WSL. On a real GPU server, run it at node bring-up and keep the output.

## Hands-on

```bash
bash labs/24-gpu/run-h1.sh   # NVIDIA GPU with 6 GiB or more, Docker with --gpus; about 1 minute after the image pull
```

Exercises (the lab README has them as "break it"):

1. Shrink `W` to 2048 × 2048 (8 MiB, inside the 32 MiB L2) and rerun batch 1. The "bandwidth" will pass the DRAM's
   theoretical peak. Explain why.
2. Copy from pageable memory instead of pinned and compare PCIe throughput.
3. Allow TF32 and rerun the FP32 matmul: what changes, and what precision do you give up?
4. Predict the knee of the sweep for FP32 weights on this card, then measure it.

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Decode is slow on an expensive GPU | Batch 1 is memory-bound: 0.7% of compute used here | Batch requests continuously; quantise; buy bandwidth (H200) rather than FLOPS |
| Measured TFLOPS far below the datasheet | Sparsity figures, small or odd shapes (latency-bound), memory-bound kernels, power or thermal limits | Compare dense figures; profile arithmetic intensity |
| Multi-GPU job scales poorly | GPUs linked by PCIe or `SYS` paths, not NVLink; P2P disabled | `nvidia-smi topo -m`; NCCL debug output; place on NVLink-connected GPUs |
| GPU idle between steps | Host-to-device copies over PCIe from pageable memory; data loader on the wrong NUMA node | Pinned memory, overlap copies, pin loaders to the GPU's node |
| One node slower than its twins | Link trained below its maximum (x8 instead of x16, or a lower generation) | `nvidia-smi --query-gpu=pcie.link.gen.current,pcie.link.gen.max,pcie.link.width.current,pcie.link.width.max` |
| Benchmarks look better than production | Working set fits in L2 | Size tests larger than the L2 (128 MiB against 32 MiB here) |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| HBM (data-centre GPUs) | 3 to 5 TB/s; decode throughput | Price, supply |
| GDDR (consumer cards) | Cheaper | Less bandwidth (253 GB/s peak here) and less memory (8 GB here) |
| SXM with NVLink | Tensor parallelism, large models across GPUs | Whole-board purchase, power (up to 700 W per H100 SXM) |
| PCIe cards | Flexible servers, lower power | Collectives over PCIe unless bridged (H100 NVL pairs with an NVLink bridge) |
| Quantisation | Fewer bytes per token, models fit | Accuracy to validate |
| Bigger batches | Tokens per second | Latency per token rises past the knee; memory for the KV cache |

## Production and senior notes

- **Size inference by bytes, not FLOPS.** A decode ceiling is the bandwidth divided by the bytes read per step.
- **Record link state at bring-up**: PCIe generation and width, `topo -m`, NVLink status. A degraded link looks like
  a slow GPU (H10).
- **The ops:byte ratio tells you which upgrade helps.** H200 over H100 adds bandwidth and memory, not FLOPS: a gain
  for decode-heavy serving, not for compute-bound training.
- **Measure your own card.** This laptop GPU's clocks moved between runs, and its batch-1 stream varied from 207 to
  243 GB/s. Watch clocks and throttle reasons on any part under sustained load (H18).

## Common misconceptions

| Misconception | Reality |
|---|---|
| "A faster GPU means more TFLOPS." | For decoding, bandwidth decides: 97% of the bandwidth bound, 0.7% of compute, measured. |
| "Batching trades latency for throughput." | Below the knee it is nearly free: 63x the tokens for 2% more step time, measured. |
| "The datasheet's FP16 number is what I get." | That number is with sparsity; dense is half, and real shapes rarely reach either. |
| "PCIe is fast enough for multi-GPU." | 12.6 GB/s here, 64 GB/s per direction for Gen 5 x16, against 900 GB/s NVLink and TB/s of HBM. |
| "GPU utilisation 100% means the GPU is busy computing." | A memory-bound kernel keeps the GPU "utilised" while using 1% of its math (H18). |

## Interview section

### Say it out loud (about 60 seconds)

> A GPU's speed for any operation is the larger of two times: bytes moved divided by memory bandwidth, and FLOPs
> divided by compute rate. LLM decoding generates one token per sequence per step, so each step reads every weight
> once and does about one FLOP per byte. That is far below a GPU's ops:byte ratio, which is about 150 on my test card
> and about 300 on an H100. So decode is memory-bound. I measured it: a 3 GiB stack of layers decoded at 97% of the
> bandwidth bound and used under 1% of compute. Batching 64 sequences gave 63 times the tokens for 2% more time,
> until the batch reached the ops:byte ratio. That is why serving engines batch continuously and quantise, and why
> H200's extra bandwidth matters. Across GPUs the same logic applies to links: PCIe is tens of GB/s, NVLink 900 GB/s
> on Hopper, so tensor parallelism needs NVLink, and topology (PCIe switches, NUMA) decides which paths are fast.

### Fundamental

**Q1. What is arithmetic intensity, and how do you use it?** FLOPs divided by bytes moved. Compare it with the GPU's
ops:byte ratio (compute rate divided by bandwidth). Below the ratio the operation is memory-bound; above it,
compute-bound.

**Q2. What do tensor cores do?** They multiply and accumulate small matrix blocks in low precision (FP16, BF16, FP8,
INT8), much faster than CUDA cores. Here FP16 matmul ran 3.8 to 3.9 times faster than FP32.

### Senior

**Q3. Estimate the best-case tokens per second for one user of an 8B FP16 model on an H100.** 16 GB of weights read
per token, at 3.35 TB/s: about 209 tokens per second, a ceiling before the KV cache and overheads. With 64 concurrent
users, nearly 64 times that in aggregate, because the step time barely moves.

**Q4. Why does topology matter for a training job?** Collectives run at the speed of the slowest path. NVLink and
PCIe switches are fast; paths through the CPU, or across sockets (`SYS`), are slow. GPUDirect RDMA needs the NIC and
GPU on the same root complex. Place jobs on NVLink-connected GPUs and pin loaders to the right NUMA node.

### Staff

**Q5. Choose between H100 and H200 for an inference fleet.** Same compute; H200 has 1.4 times the bandwidth and 141 GB
of memory. Decode-heavy serving gains up to the bandwidth ratio, and bigger batches or contexts fit. Compute-bound
prefill-heavy or training work gains little. Decide with the workload's mix and the cost per million tokens (H8).

## One-screen cheat sheet

| | |
|---|---|
| Roofline | time ≈ max(bytes / bandwidth, FLOPs / compute); intensity vs ops:byte |
| ops:byte (dense FP16) | this card ~150 (measured) · H100 SXM ~295 · H200 ~206 (computed from datasheets) |
| Decode | ~1 FLOP/B: memory-bound; ceiling = bandwidth / bytes per step |
| Lab decode | batch 1: 75.8 tok/s = 97% of bound · batch 64: 63x for +2% step time · knee ~128 to 256 |
| Links (H100) | HBM3 3.35 TB/s · NVLink 900 GB/s · PCIe Gen 5 64 GB/s per direction |
| Lab PCIe | Gen 4 x8: 12.2 to 13.2 GB/s, ~19x below device memory |
| Topology | `nvidia-smi topo -m`: NV# > PIX > PXB > PHB > NODE > SYS; not supported on WSL |
| Footnotes | "with sparsity" = 2x dense |

## Self-check

1. Why did the sweep's time stay flat from batch 1 to 128 and then rise?
2. An H200 has the same FLOPS as an H100. Why can it decode faster?
3. Why does the lab's `W` need to be larger than the L2 cache?

<details markdown="1"><summary>Answers</summary>

1. Each batch reads the same 128 MiB of weights. Up to the ops:byte ratio (about 150 here), the time is the read time
   and the extra rows' math hides under it. Past it, math takes longer than the read.
2. Decode is memory-bound, so its ceiling is bandwidth divided by bytes per step. 4.8 against 3.35 TB/s is 1.4 times.
3. Otherwise repeated runs read it from L2, not DRAM, and the measured "bandwidth" would exceed the DRAM's peak.

</details>

## Sources

- NVIDIA: GPU Performance Background User's Guide (SMs, tensor cores, arithmetic intensity, ops:byte, V100 examples).
  <https://docs.nvidia.com/deeplearning/performance/dl-performance-gpu-background/index.html>
- NVIDIA: Matrix Multiplication Background User's Guide.
  <https://docs.nvidia.com/deeplearning/performance/dl-performance-matrix-multiplication/index.html>
- NVIDIA: CUDA C++ Best Practices Guide, theoretical and effective bandwidth.
  <https://docs.nvidia.com/cuda/cuda-c-best-practices-guide/index.html>
- NVIDIA: H100 product page and specifications (FP16 with sparsity, 3.35 TB/s, NVLink 900 GB/s, PCIe Gen 5 128 GB/s).
  <https://www.nvidia.com/en-us/data-center/h100/>
- NVIDIA: H200 product page (141 GB HBM3e, 4.8 TB/s). <https://www.nvidia.com/en-us/data-center/h200/>
- NVIDIA Technical Blog: NVIDIA Hopper Architecture In-Depth (132 SMs, 50 MB L2, HBM3 stacks, PCIe Gen 4 and 5
  bandwidth). <https://developer.nvidia.com/blog/nvidia-hopper-architecture-in-depth/>
- NVIDIA: NVLink and NVLink Switch (generations, bandwidth per GPU, domains, SHARP).
  <https://www.nvidia.com/en-us/data-center/nvlink/>
- NVIDIA Technical Blog: Mastering LLM Techniques: Inference Optimization (prefill and decode, memory-bound decode).
  <https://developer.nvidia.com/blog/mastering-llm-techniques-inference-optimization/>
- NVIDIA: nvidia-smi documentation (`topo -m` legend; not supported on WSL).
  <https://docs.nvidia.com/deploy/nvidia-smi/index.html>
- NVIDIA: NCCL environment variables (`NCCL_P2P_LEVEL`).
  <https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/env.html>
- NVIDIA: GPUDirect RDMA documentation (root complex, PCIe paths).
  <https://docs.nvidia.com/cuda/gpudirect-rdma/index.html>
- NVIDIA: GeForce RTX 40 Series laptops, specifications (CUDA cores, memory).
  <https://www.nvidia.com/en-us/geforce/laptops/40-series/>
- Handbook lab: `labs/24-gpu/run-h1.sh` and `h1_bench.py`, runs 1 and 2 on 2026-12-05 (RTX 4070 Laptop GPU, driver
  621.47, `pytorch/pytorch:2.15.0-cuda13.4-cudnn9-runtime` by digest).
