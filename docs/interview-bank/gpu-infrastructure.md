# Interview bank: GPU infrastructure

Entries for Part H (H1 to H10). Answer aloud before opening each block. Tags use the format `track · level · topic`.
Entries are added with each chapter. Questions worked inside a chapter's interview section are not repeated here.

Numbers marked measured come from one GeForce RTX 4070 Laptop GPU in the handbook's lab (`labs/24-gpu`). Use them as
ratios, not as benchmarks. Data-centre figures are from NVIDIA's documentation.

---

### GPU-01 Why is LLM inference often memory-bandwidth bound?

`ML platform, SRE · fundamental · roofline`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Whether you can reason from bytes and FLOPs rather than repeat the phrase.

**Strong spoken answer.** Inference has two phases:

- **Prefill** runs the prompt's tokens through the model together. That is matrix-matrix work, and usually
  compute-bound.
- **Decode** generates one token per sequence per step, and every step reads all the weights once. For one sequence
  that is about one FLOP per byte read.

A GPU's ops:byte ratio is its compute rate divided by its bandwidth: around 300 for an H100 in dense FP16, and about
150 on the card I measured. Decode at one FLOP per byte sits far below that line, so its time is the time to read the
weights, plus the KV cache.

In a lab, a 3 GiB stack of layers decoded at 97% of the bandwidth bound and used under 1% of the GPU's compute.

**Follow-up chain.**

1. *So what do you do about it?* Do more work per byte: batch many sequences (continuous batching), quantise the
   weights, or buy bandwidth.
2. *When does batching stop helping?* When the batch reaches about the ops:byte ratio and the step becomes
   compute-bound. In the lab the step time doubled between batch 128 and 256.

**Weak answer and red flags.** "Because the model is big" with no bytes-per-step reasoning. Or "add more GPUs".

**Chapter:** [H1](../08-ai-gpu-infra/01-gpu-fundamentals.md).

</details>

### GPU-02 Estimate the decode throughput of a 70B model in FP16 on eight H100s with tensor parallelism.

`ML platform · senior · estimation`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Back-of-the-envelope arithmetic, with its assumptions stated.

**Strong spoken answer.**

1. **Weights.** 70 billion parameters × 2 bytes is 140 GB. Split eight ways, that is 17.5 GB per GPU.
2. **Ceiling.** Each GPU reads its share every step at up to 3.35 TB/s, about 5.2 ms. That puts the ceiling near 190
   steps per second, so about 190 tokens per second for one sequence.
3. **Real speed is lower.** Each layer also needs all-reduces over NVLink, and the GPUs read the KV cache.
4. **Batching.** Many sequences cost little more per step until the batch nears the ops:byte ratio. So the
   aggregate tokens per second scales with the batch, while each user's speed stays near the per-step number.

I would state all of that as a ceiling, then measure.

**Follow-up chain.**

1. *Why not across two servers over InfiniBand?* The per-layer all-reduce would cross a much slower link. Tensor
   parallelism stays inside an NVLink domain, and you add pipeline or data parallelism across nodes.
2. *How does FP8 change it?* Half the bytes, so roughly twice the ceiling, if the accuracy holds.

**Weak answer and red flags.** Starting from the TFLOPS figure, or forgetting that the bound is per step, not per
user.

**Chapter:** [H1](../08-ai-gpu-infra/01-gpu-fundamentals.md); serving in H15.

</details>

### GPU-03 The datasheet says 1,979 TFLOPS FP16. Our training job sees a fraction of that. Why?

`ML platform, SRE · senior · performance`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing what a peak figure means and where the rest goes.

**Strong spoken answer.** I work through the gaps in order:

1. **Sparsity.** The H100 table gives 1,979 "with sparsity". Dense is about half.
2. **Clocks.** Peak assumes boost clocks within the power limit.
3. **Memory-bound operations.** Normalisation, activations and attention at small sizes are limited by bytes, not
   math. NVIDIA's background guide lists them.
4. **Shapes.** Small or misaligned matrices leave the GPU latency-bound, with too few thread blocks to fill the SMs.
5. **Waiting.** The GPU sits idle for data loading, host-to-device copies and communication.

I would measure model FLOPs utilisation against the dense figure, then profile: compute or memory per kernel, gaps
between kernels, communication time. On a laptop GPU, a big FP16 matmul reached 37 TFLOPS. The same GPU at batch 1
reached 0.24.

**Follow-up chain.**

1. *What is a good MFU?* It depends on the model and the scale. Compare with your own baseline and published runs of
   similar models, not with 100%.

**Weak answer and red flags.** Blaming the driver, or assuming the datasheet number is the dense one.

**Chapter:** [H1](../08-ai-gpu-infra/01-gpu-fundamentals.md); signals in H18.

</details>

### GPU-04 What does NVLink buy over PCIe, and when are PCIe GPUs the right choice?

`ML platform, Infra · senior · interconnect`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Connecting link bandwidth to the parallelism strategy.

**Strong spoken answer.** On Hopper, NVLink gives 900 GB/s per GPU. PCIe Gen 5 gives 128 GB/s in total, 64 each
way, and NVSwitch connects all 8 GPUs of a server at full NVLink speed. That matters when GPUs exchange data every
step: tensor parallelism does an all-reduce in every layer, and large data-parallel jobs exchange gradients often.

PCIe cards are the right choice when the model fits on one GPU, or when work is mostly independent:

- inference replicas;
- small fine-tunes;
- batch jobs.

They are also cheaper and easier to power. Some PCIe parts pair over an NVLink bridge, like the H100 NVL.

**Follow-up chain.**

1. *How would you check what a node has?* `nvidia-smi topo -m`: `NV#` entries between GPUs, against `PIX`, `PHB` or
   `SYS`.

**Weak answer and red flags.** "NVLink is faster" with no link to which workloads need it.

**Chapter:** [H1](../08-ai-gpu-infra/01-gpu-fundamentals.md).

</details>

### GPU-05 Read this: `nvidia-smi topo -m` shows `SYS` between GPU0 and GPU4. What does it mean for a job?

`Infra, SRE · senior · topology`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The topology legend, and NUMA.

**Strong spoken answer.** `SYS` means the path crosses PCIe and the link between CPU sockets (QPI or UPI): the two
GPUs are on different NUMA nodes and have no NVLink between them.

- Collectives between them are slow.
- NCCL may not use direct peer-to-peer at that distance; `NCCL_P2P_LEVEL` sets the cut-off.
- GPUDirect RDMA from a NIC on the other socket may perform badly or not work at all.

For a job I would:

- place its GPUs within one NVLink or `PIX` domain;
- pair each GPU with the NIC under its own switch;
- pin data loaders and pinned memory to the GPU's NUMA node.

**Follow-up chain.**

1. *How does Kubernetes help?* The kubelet's Topology Manager can align CPUs and devices to a NUMA node (H6). The
   scheduler alone does not know.

**Weak answer and red flags.** Treating every GPU in a server as equal.

**Chapter:** [H1](../08-ai-gpu-infra/01-gpu-fundamentals.md).

</details>

### GPU-06 Why do benchmark numbers sometimes beat the GPU's memory bandwidth?

`ML platform · fundamental · measurement`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Measurement hygiene.

**Strong spoken answer.** Because the data came from cache, not from DRAM. If the working set fits in L2, repeated
iterations read it at cache speed. The lab card has 32 MiB of L2 and the H100 SXM 50 MB.

To measure DRAM:

- size the data several times larger than L2;
- count read and write bytes as the CUDA Best Practices Guide defines effective bandwidth;
- time with device events after a warm-up;
- compare with the theoretical figure from the memory clock and bus width.

Copy bandwidth also comes out lower than read-only bandwidth: 227.5 against 245 GB/s on the lab card.

**Follow-up chain.**

1. *Why use pinned memory to measure PCIe?* The Best Practices Guide says page-locked (pinned) memory reaches the
   highest host-to-device bandwidth; pageable copies understate the link.

**Weak answer and red flags.** Trusting a number above the theoretical peak.

**Chapter:** [H1](../08-ai-gpu-infra/01-gpu-fundamentals.md).

</details>
