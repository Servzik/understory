# Interview bank: GPU infrastructure

Entries for Part H (H1 to H10 and H19 to H21). Answer aloud before opening each block. Tags use the format `track · level · topic`.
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

### GPU-07 How does a container see a GPU?

`ML platform, Infra · fundamental · container toolkit`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The image/host split and the injection mechanism.

**Strong spoken answer.** The image carries the CUDA runtime and libraries but no driver. At start, NVIDIA's toolkit
adds the GPU device nodes and bind-mounts the driver's user-space libraries (`libcuda.so.1`, NVML, the PTX JIT
compiler) and tools like `nvidia-smi` from the host, then updates the linker cache. It works in one of two ways:

- **Legacy.** `nvidia-container-runtime` wraps runc and adds a prestart hook. The hook calls
  `nvidia-container-cli`, driven by `NVIDIA_VISIBLE_DEVICES` and `NVIDIA_DRIVER_CAPABILITIES`.
- **CDI.** A YAML spec lists exactly those edits per device, and the engine applies it.

On Docker Desktop I read the spec: `/dev/dxg`, 143 read-only mounts and two hooks.

**Follow-up chain.**

1. *What if you set `NVIDIA_VISIBLE_DEVICES=all` with plain runc?* Nothing. Only NVIDIA's runtime reads it; the lab's
   plain container had no device.
2. *Where does Kubernetes come in?* The device plugin decides which GPUs; the runtime and toolkit inject them (H3).

**Weak answer and red flags.** "The driver is in the CUDA image", or "Docker passes the GPU through".

**Chapter:** [H2](../08-ai-gpu-infra/02-software-stack.md).

</details>

### GPU-08 State the CUDA driver and runtime compatibility rules.

`ML platform · senior · compatibility`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing which way compatibility runs, and its exceptions.

**Strong spoken answer.** A newer driver runs older CUDA runtimes; that is backward compatibility and always holds. I
ran CUDA 11.8, 12.9 and 13.5 runtimes on a 13.5 driver.

An older driver can run a newer runtime in two cases:

- **Same major version.** Minor version compatibility, from CUDA 11 on: the minimum drivers are 580 for 13.x, 525 for
  12.x and 450 for 11.x. It needs SASS, not PTX, and some features are limited.
- **Across major versions.** Only with the forward-compatibility package, which ships a newer user-mode driver and
  works on data-centre GPUs, some NGC-ready RTX cards and Jetson.

**Follow-up chain.**

1. *Why does minor version compatibility exclude PTX?* The driver compiles PTX, and a newer toolkit's PTX is unknown
   to an older driver. The lab's PTX 99.9 failed with `CUDA_ERROR_UNSUPPORTED_PTX_VERSION`.
2. *What does `nvidia-smi`'s CUDA version mean?* The newest CUDA the driver supports, now "CUDA UMD Version".

**Weak answer and red flags.** "The versions must match", or "upgrade CUDA in the image to fix an old driver".

**Chapter:** [H2](../08-ai-gpu-infra/02-software-stack.md).

</details>

### GPU-09 A training pod logs "CUDA driver version is insufficient for CUDA runtime version". Debug it.

`SRE, ML platform · senior · troubleshooting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Not jumping to "upgrade the driver".

**Strong spoken answer.** That message means the runtime could not find a driver new enough, and "no driver at all"
produces the same code. In the lab, a container without the GPU flag reported `cudaErrorInsufficientDriver` with
driver version 0.

So I check in this order:

1. Did the pod request `nvidia.com/gpu`, and does the container have the device nodes and `nvidia-smi`?
2. Is the node's runtime configured for the NVIDIA toolkit, or is the CDI spec present?
3. Only then compare the image's CUDA version with the node's driver against the compatibility rules.

The fix is a node pool with a newer driver, an image built on an older CUDA, or the compat package on data-centre
GPUs.

**Follow-up chain.**

1. *How do you stop this reaching production?* Node labels for the driver version and pod affinity per image family,
   plus a startup check that logs both versions.

**Weak answer and red flags.** Reinstalling drivers on the node before checking that the pod got a GPU at all.

**Chapter:** [H2](../08-ai-gpu-infra/02-software-stack.md).

</details>

### GPU-10 What is CDI and why are GPU stacks moving to it?

`Infra, Platform · senior · CDI`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing the current mechanism, not only the 2019 one.

**Strong spoken answer.** The Container Device Interface is an open spec: a JSON or YAML file per vendor that says,
for each named device, which device nodes, mounts, hooks and environment variables a container needs. Engines that
support it (Docker, Podman, containerd, CRI-O) apply those edits directly. A GPU is then requested by name, such as
`nvidia.com/gpu=0`, instead of through an environment variable read by a runc wrapper.

NVIDIA generates the spec with `nvidia-ctk cdi generate`. Since toolkit 1.18 a systemd service refreshes it on driver
changes, though not on driver removal or MIG reconfiguration.

The gains:

- one mechanism for all engines;
- explicit device names;
- better rootless support.

The cost is that the spec must stay in sync with the node.

**Follow-up chain.**

1. *What did you see change in behaviour?* On the CDI path, `NVIDIA_REQUIRE_CUDA=cuda>=99.0` did not stop the
   container, and `capabilities=utility` still got `libcuda`.

**Weak answer and red flags.** Not knowing what is in the spec, or thinking CDI is Kubernetes-only.

**Chapter:** [H2](../08-ai-gpu-infra/02-software-stack.md).

</details>

### GPU-11 Why should you never copy the NVIDIA driver libraries into an image?

`ML platform · fundamental · images`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Understanding that user-mode and kernel-mode drivers must match.

**Strong spoken answer.** `libcuda` and the other user-space driver libraries are versioned with the host's kernel
driver. The toolkit injects the host's copies at start so they always match. A baked-in copy works on the build
machine and breaks on every node with a different driver.

The exception is NVIDIA's forward-compatibility package, a supported newer user-mode driver for data-centre GPUs. Even
that one failed on a GeForce card under WSL in the lab: `cuInit` returned `CUDA_ERROR_NO_DEVICE`. On WSL, NVIDIA says
the Windows driver is the only one to install.

**Follow-up chain.**

1. *What belongs in the image then?* The CUDA runtime and libraries (cudart, cuBLAS, cuDNN, NCCL) for one CUDA version,
   and SASS for every GPU architecture you run.

**Weak answer and red flags.** "It makes the image self-contained."

**Chapter:** [H2](../08-ai-gpu-infra/02-software-stack.md).

</details>

---

### GPU-12 How does `nvidia.com/gpu: 1` in a pod spec become a device in the container?

`Infra, Platform · fundamental · device plugins`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Whether you can trace the path end to end and separate counting from injection.

**Strong spoken answer.** Kubernetes only counts. A device plugin on the node registers `nvidia.com/gpu` with the
kubelet over a Unix socket and streams its device IDs with health; the kubelet publishes that as the node's capacity
and allocatable. The API server checks the request (an integer, in limits), and the scheduler picks a node with
enough allocatable. On the node, the kubelet's device manager picks device IDs and calls the plugin's `Allocate`, which
returns what the container needs: device nodes, mounts, environment variables, annotations or CDI device names. The
runtime applies them, with NVIDIA's hook or CDI doing the actual injection (H2).

In the lab, a 180-line plugin did this for a real GPU on kind. Its `Allocate` returned `/dev/dxg`, a mount of the
driver libraries and `LD_LIBRARY_PATH`, and `nvidia-smi` and CUDA worked in a plain Python image.

**Follow-up chain.**

1. *What does NVIDIA's plugin return by default?* An environment variable, `NVIDIA_VISIBLE_DEVICES` with GPU UUIDs
   (`DEVICE_LIST_STRATEGY=envvar`); other strategies use mounts or CDI names.
2. *What if the node's runtime is plain runc?* The variable is ignored: the pod is charged a GPU and gets none. Hence
   the `nvidia` default runtime, a `RuntimeClass`, or CDI.
3. *What happens on a kubelet restart?* The kubelet deletes the plugin sockets; plugins must notice and register
   again.

**Weak answer and red flags.** "The scheduler mounts the GPU." "Kubernetes talks to the NVIDIA driver."

**Chapter:** [H3](../08-ai-gpu-infra/03-gpus-in-kubernetes.md).

</details>

---

### GPU-13 A GPU pod is Pending. How do you find out why?

`SRE, Platform · senior · scheduling`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Reading scheduler messages and knowing the few causes behind them.

**Strong spoken answer.** I read the `FailedScheduling` event: it counts nodes per reason. Then:

- `Insufficient nvidia.com/gpu` on every GPU node: compare capacity, allocatable and allocated in
  `kubectl describe node`. All held means real demand; allocatable below capacity means an unhealthy device or a lost
  plugin; no `nvidia.com/gpu` at all means the plugin never registered.
- `untolerated taint(s)`: the pod lacks the GPU taint's toleration.
- `didn't match Pod's node affinity/selector`: a product label nobody has, or GFD is not labelling.
- `Insufficient` while the cluster total is enough: fragmentation, since a pod must fit on one node.

The lab produced each message: a 4-GPU pod stayed Pending with 6 GPUs free, 2 on each of three nodes.

**Follow-up chain.**

1. *How would you stop fragmentation?* Bin-pack GPU nodes, pool nodes by pod size, gang-schedule jobs (H6).
2. *Pending only on new nodes after an upgrade?* Plugin or driver failed there: check the plugin pod and the
   operator's validators.

**Weak answer and red flags.** "Add more nodes" before reading the event.

**Chapter:** [H3](../08-ai-gpu-infra/03-gpus-in-kubernetes.md).

</details>

---

### GPU-14 What does each GPU Operator pod do?

`Platform · senior · GPU Operator`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing that each pod solves one node-level problem from H2.

**Strong spoken answer.** The operator itself is configured by the `ClusterPolicy` resource. Node Feature Discovery
labels hardware. The driver DaemonSet runs the NVIDIA driver as a container, and steps aside on nodes with a
pre-installed driver. The container toolkit DaemonSet configures the runtime so containers can get GPUs. The device
plugin registers `nvidia.com/gpu`. GPU Feature Discovery labels GPU properties such as the product. DCGM Exporter
exposes GPU metrics, and the validator pods check that the stack works. MIG Manager handles MIG layouts. Since
v25.10 the Operator uses CDI by default instead of making `nvidia` the default runtime.

**Follow-up chain.**

1. *Nodes come with a driver baked into the image. What do you change?* `driver.enabled=false` (and
   `toolkit.enabled=false` if the toolkit is there too).
2. *How do you know a node is ready for GPU work?* Operator pods Running or Completed, `ClusterPolicy` ready, and
   `nvidia.com/gpu` in allocatable.

**Weak answer and red flags.** "It's the device plugin with a Helm chart."

**Chapter:** [H3](../08-ai-gpu-infra/03-gpus-in-kubernetes.md).

</details>

---

### GPU-15 A GPU fails while a pod is using it. What does Kubernetes do?

`SRE · senior · device health`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing the limits of device health in Kubernetes.

**Strong spoken answer.** Less than people expect. The device plugin reports the device unhealthy in its
`ListAndWatch` stream; the kubelet lowers allocatable but not capacity, and stops giving that device to new pods. The
pod already using it keeps it and keeps running until its code fails. In the lab, allocatable dropped to 0 within 3
to 5 seconds, the running pod stayed Running, and a new pod stayed Pending even after the device was free. Since
v1.36, `allocatedResourcesStatus` in the pod's status shows the device as Unhealthy, so the failure can be tied to
the pod. Remediation (drain, reset, replace) is up to your tooling.

**Follow-up chain.**

1. *What did the pod status say when the plugin itself was removed?* Still Healthy, although allocatable was 0
   (measured). Absence of a plugin is not reported as device failure.
2. *How would you automate remediation?* DCGM health and XID alerts, cordon, checkpoint-aware drain (H10).

**Weak answer and red flags.** "Kubernetes reschedules the pod onto a healthy GPU."

**Chapter:** [H3](../08-ai-gpu-infra/03-gpus-in-kubernetes.md).

</details>

---

### GPU-16 Why can't a pod request `nvidia.com/gpu: 0.5`?

`ML platform · fundamental · extended resources`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Extended resource rules, and that sharing is done outside the count.

**Strong spoken answer.** Extended resources are integers and cannot be overcommitted. The API server rejects
`500m` with "must be an integer", and a request without a limit with "Limit must be set for non overcommitable
resources" (both measured). Sharing a GPU is done by making one physical GPU appear as several devices: time-slicing
or MPS replicas, or MIG instances with their own resource names. The scheduler still counts whole devices (H5).

**Follow-up chain.**

1. *What does a time-sliced replica guarantee?* Nothing about memory or compute isolation: it is the same GPU
   advertised several times (H5).
2. *What can express "a GPU with at least 40 GB"?* Labels and selectors today, or DRA's attribute-based requests (H4).

**Weak answer and red flags.** "Use 500m like CPU."

**Chapter:** [H3](../08-ai-gpu-infra/03-gpus-in-kubernetes.md).

</details>

---

### GPU-17 What can Dynamic Resource Allocation express that `nvidia.com/gpu: 2` cannot?

`Platform, Infra · senior · DRA`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Whether you know DRA by what it does, not by its object names.

**Strong spoken answer.** A count says how many, never which. With DRA a driver publishes devices with typed
attributes and capacities, and a claim filters them with CEL: "memory at least 80 GiB". It adds constraints across
devices (two on one NUMA node), alternatives in order (one large, else two small), one claim shared by several pods,
partitions of one GPU that the scheduler accounts for, capacity shares of one device, admin access to devices already
in use, and taints on single devices. The scheduler picks the devices and the node together. I measured each of these
on v1.37 with KWOK nodes and hand-published ResourceSlices.

**Follow-up chain.**

1. *What did you lose?* Preemption: a high-priority pod waited for a DRA device while a device-plugin GPU was
   preempted.
2. *Who does the node-side work?* The driver's kubelet plugin, through NodePrepareResources and CDI.

**Weak answer and red flags.** "It's the new device plugin API." "It lets you request half a GPU" with nothing on how.

**Chapter:** [H4](../08-ai-gpu-infra/04-dynamic-resource-allocation.md).

</details>

---

### GPU-18 How mature is DRA in Kubernetes v1.37?

`Platform · fundamental · DRA`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Precise, sourced maturity claims instead of "it's alpha".

**Strong spoken answer.** The core is stable since v1.35 and served as `resource.k8s.io/v1`. Prioritized lists and
admin access went stable in v1.36; extended resource allocation through DRA and device taints in v1.37. Partitionable
devices and consumable capacity are beta and on by default. Workload claims for pod groups are beta but off; node
allocatable resources and several attribute features are alpha. The scheduler still does not preempt for DRA devices.
Driver maturity is a separate question: NVIDIA's DRA driver officially supports ComputeDomains, not yet GPU
allocation.

**Follow-up chain.**

1. *An old driver fails on 1.37. Why?* It speaks `v1beta1` or `v1beta2`, which must be enabled by hand.

**Weak answer and red flags.** One word for the whole feature set; no distinction between API and driver maturity.

**Chapter:** [H4](../08-ai-gpu-infra/04-dynamic-resource-allocation.md).

</details>

---

### GPU-19 How would you migrate a GPU fleet from the device plugin to DRA?

`Platform · staff · migration`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** A staged plan that keeps existing workloads running.

**Strong spoken answer.** Pool by pool. On one node pool, install the DRA driver and remove the device plugin: a given
node serves an extended resource from one or the other. Create a DeviceClass with `extendedResourceName:
nvidia.com/gpu`, so unchanged pods that ask for `nvidia.com/gpu` get devices through claims Kubernetes generates. I
measured this path: a pod asking for 2 of the mapped resource got two DRA devices, and the node's allocatable never
listed the resource. Then move the workloads that need attributes, sharing or topology to explicit claims.

Gate each step on driver support for the features you need, and on how the batch system treats claims. Add a plan for
the loss of preemption, and update runbooks: drains use device taints, and the driver must be drained last.

**Follow-up chain.**

1. *What monitoring changes?* "Allocatable below capacity" no longer covers DRA devices. Watch claims, slices, the
   `resource_claim` workqueue and the kubelet's `dra_operations_duration_seconds`.

**Weak answer and red flags.** Big-bang cutover; no mention of preemption or driver support.

**Chapter:** [H4](../08-ai-gpu-infra/04-dynamic-resource-allocation.md).

</details>

---

### GPU-20 A pod with a ResourceClaim is Pending. How do you debug it?

`SRE · senior · DRA troubleshooting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing where DRA failures show up.

**Strong spoken answer.** First, is it unscheduled or stuck on the node? If unscheduled, the event says `cannot
allocate all claims` for any shortage, so I compare the claim's class, selectors, count and constraints with
`kubectl get resourceslices -o yaml`. A `CEL runtime error: no such key` means a selector reads an attribute some
device lacks; one such device blocked the pod everywhere in my lab. A missing named claim also keeps it Pending. If
the pod is bound but `ContainerCreating`, the kubelet event says whether the driver is registered on the node; in the
lab it said `DRA driver ... is not registered`. Then I check the driver's logs for prepare errors.

**Follow-up chain.**

1. *High-priority pod, all devices busy?* No preemption for DRA: free a device or rely on admission and quota.

**Weak answer and red flags.** Looking only at node allocatable.

**Chapter:** [H4](../08-ai-gpu-infra/04-dynamic-resource-allocation.md).

</details>

---

### GPU-21 How do you take one faulty GPU out of service with DRA?

`SRE · senior · device taints`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Operating DRA devices, not just requesting them.

**Strong spoken answer.** With a DeviceTaintRule that selects that device by driver, pool and name. I start with
`effect: None`, a dry run whose status says how many pods would be evicted. Then `NoSchedule`: running pods stay, new
claims avoid the device. Then `NoExecute` once the job has checkpointed: the device-taint eviction controller deletes
the pods using it, in under a second in the lab. Claims can tolerate the taint, with a delay, to buy time. Deleting
the rule returns the device.

**Follow-up chain.**

1. *And with the device plugin?* The plugin must report the device unhealthy; allocatable drops but running pods are
   not evicted (H3).

**Weak answer and red flags.** Cordoning the whole node to drain one GPU.

**Chapter:** [H4](../08-ai-gpu-infra/04-dynamic-resource-allocation.md).

</details>

---

### GPU-22 What isolation does GPU time-slicing lack?

`Platform · fundamental · sharing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing that time-slicing shares everything except the clock.

**Strong spoken answer.** Almost all of it. Workloads take turns on the whole GPU, and nothing limits their memory: a
neighbour can take the memory you need, or slow yours. In the lab, a neighbour holding 6 GiB made a process's first
writes about 4 times slower, and nothing stopped either allocation. NVIDIA documents no memory or fault isolation between
replicas. Compute has no guaranteed share either. Two saturating processes each took 2.5 times as long, and total
throughput fell to about 80%.

**Follow-up chain.**

1. *Did a fault in one process kill the other in your lab?* No: an illegal-address fault stayed in its context. GPU
   resets and fatal errors are another matter, and NVIDIA's README assumes a shared fault domain.
2. *What gives memory limits?* MPS (per-client limit) or MIG (hardware slices).

**Weak answer and red flags.** "Each pod gets a quarter of the GPU."

**Chapter:** [H5](../08-ai-gpu-infra/05-sharing-gpus.md).

</details>

---

### GPU-23 When do you choose MIG over MPS?

`Platform · senior · sharing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Matching isolation needs to mechanisms.

**Strong spoken answer.** MIG when isolation is the requirement: untrusted tenants, latency SLOs, guaranteed memory.
It partitions a data-centre GPU into up to seven instances, each with its own SMs, memory, L2 cache and bandwidth. MPS
when one team's processes each underuse the GPU: kernels from different clients run concurrently, with optional
per-client thread and memory limits. But a fatal fault in one client is reported to every client, and MPS is
Linux-only and experimental in NVIDIA's device plugin. If the GPU has no MIG, as on GeForce cards, MIG is not an
option at all.

**Follow-up chain.**

1. *Can you combine them?* Time-slicing can share a MIG instance. The device plugin does not support MPS on
   MIG-enabled GPUs.

**Weak answer and red flags.** "MPS is MIG in software."

**Chapter:** [H5](../08-ai-gpu-infra/05-sharing-gpus.md).

</details>

---

### GPU-24 A pod asks for `nvidia.com/gpu: 2` on a time-sliced node. What does it get?

`ML platform · senior · sharing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Replicas as access, not share.

**Strong spoken answer.** Two replicas, which may be two handles to the same GPU, and no more GPU time than a
1-replica pod. NVIDIA documents this, and I measured it: a 2-replica pod got two device IDs and the same launch time
as the 1-replica pods next to it. Setting `failRequestsGreaterThanOne: true` rejects such requests at admission so
nobody pays for a share they don't get.

**Follow-up chain.**

1. *So what are replicas for?* A density cap: at most N pods per GPU.

**Weak answer and red flags.** "It gets twice the compute."

**Chapter:** [H5](../08-ai-gpu-infra/05-sharing-gpus.md).

</details>

---

### GPU-25 How are MIG profiles named and applied in Kubernetes?

`Infra · senior · MIG`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Practical MIG operations.

**Strong spoken answer.** Profiles are `<SM slices>g.<memory>gb`. An H100 80GB offers `1g.10gb` up to seven times,
`2g.20gb` three, `3g.40gb` two, and `7g.80gb` whole. With the GPU Operator you pick a strategy at install. `single`
exposes MIG devices as `nvidia.com/gpu` and needs one profile on every GPU of the node. `mixed` exposes per-profile
resources like `nvidia.com/mig-1g.10gb`. Then you label the node `nvidia.com/mig.config=all-1g.10gb`, and MIG Manager
terminates GPU pods there, applies the layout and reports `nvidia.com/mig.config.state`.

**Follow-up chain.**

1. *Operational impact?* Changing layouts evicts GPU pods, and some platforms reboot the node: treat it as
   maintenance, and keep a few standard layouts per pool.

**Weak answer and red flags.** Thinking the strategy setting enables MIG.

**Chapter:** [H5](../08-ai-gpu-infra/05-sharing-gpus.md).

</details>

---

### GPU-26 Should you time-slice a GPU that is already 90% utilised?

`SRE · senior · capacity`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing that sharing has a cost.

**Strong spoken answer.** No. Sharing pays when workloads leave the GPU idle. When each would fill it, the workloads
just take turns and lose time switching. In the lab, two saturating processes delivered 80% of one process's
throughput, and four delivered 78%. That machine schedules through WSL 2, so the exact loss is platform-specific, but
the direction holds. I'd look at utilisation per workload first, then share the idle ones, and give a busy GPU to one
workload.

**Follow-up chain.**

1. *What about workloads with small kernels?* That is MPS's case: concurrent kernels can fill idle SMs.

**Weak answer and red flags.** "More pods per GPU always means better utilisation."

**Chapter:** [H5](../08-ai-gpu-infra/05-sharing-gpus.md).

</details>

---

### GPU-27 Why does the default Kubernetes scheduler waste GPUs, and how do you fix it?

`Platform · senior · bin-packing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Scoring strategies and fragmentation.

**Strong spoken answer.** Its NodeResourcesFit scoring defaults to least-allocated, so pods go to the emptiest nodes.
For GPUs that scatters free capacity. I measured sixteen 1-GPU pods landing 4 per node on four 8-GPU nodes, and an
8-GPU pod then stayed Pending with 16 GPUs free. I fixed it with a profile that scores `MostAllocated` with
`nvidia.com/gpu` weighted, and with the spreading score plugins disabled. The same pods then filled two nodes and the
big pod ran. It also leaves whole nodes empty for the autoscaler.

**Follow-up chain.**

1. *Downside?* A node failure takes out more pods; services that want spreading should not use that profile.

**Weak answer and red flags.** "Add more GPUs."

**Chapter:** [H6](../08-ai-gpu-infra/06-scheduling-gpus.md).

</details>

---

### GPU-28 What is gang scheduling and why does distributed training need it?

`ML platform · fundamental · gang scheduling`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The partial-placement deadlock.

**Strong spoken answer.** Synchronous training needs all its workers at once. The default scheduler binds pods one by
one, so two jobs arriving together can each get part of the cluster and wait for each other forever. I measured
exactly that: two jobs that each needed all 32 GPUs ended up with 4 of 8 workers each. Gang scheduling binds a group
all-or-nothing. With PodGroups and `minCount: 8`, one job got all eight and the other waited holding nothing, then ran
two to three seconds after the first was gone.

**Follow-up chain.**

1. *Where does it come from?* Native PodGroups (Kubernetes v1.37 beta, off by default), Kueue admission, or Volcano
   and YuniKorn schedulers.

**Weak answer and red flags.** "Use a Job with parallelism."

**Chapter:** [H6](../08-ai-gpu-infra/06-scheduling-gpus.md).

</details>

---

### GPU-29 How does native gang scheduling work in Kubernetes v1.37?

`Platform · senior · Workload API`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Current API knowledge, with its maturity.

**Strong spoken answer.** It is the Workload API in `scheduling.k8s.io/v1beta1`, beta and disabled by default behind
the `GenericWorkload` gate. A Workload holds PodGroupTemplates with a `basic` or `gang` policy; PodGroups are the
runtime units, and pods join one through `spec.schedulingGroup.podGroupName`. The scheduler holds a gang's pods until
the PodGroup exists and `minCount` pods have been created. Then it decides placement for the group at once, and binds
at least `minCount` or nothing. In the lab, three of four pods sat with no scheduling condition, and the fourth
released all four in about 0.55 seconds. The Job controller is the only built-in controller that creates PodGroups,
and workload-aware preemption treats a PodGroup as one preemptor.

**Follow-up chain.**

1. *Would you run it in production today?* Only where the gate is supported by your provider. Otherwise Kueue or
   Volcano, which are mature.

**Weak answer and red flags.** Claiming it is GA, or that it does not exist.

**Chapter:** [H6](../08-ai-gpu-infra/06-scheduling-gpus.md).

</details>

---

### GPU-30 How do you keep a training job's workers in one rack or NVLink domain?

`Infra · senior · topology`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Topology as labels, and the cost of constraints.

**Strong spoken answer.** Label nodes with their domain, then constrain placement. Pod affinity on that key works pod
by pod but cannot promise the whole job fits. Topology-aware workload scheduling (alpha) puts
`schedulingConstraints.topology` on a gang PodGroup, and the scheduler simulates the whole group per domain. In the
lab a gang of four 4-GPU pods filled one rack exactly. A gang of five could not fit in any rack and stayed unplaced
even though 32 GPUs were free; without the constraint it ran across both racks. Inside a node, the kubelet's Topology
Manager aligns GPUs with CPUs on a NUMA node.

**Follow-up chain.**

1. *When would you drop the constraint?* When waiting costs more than a slower, spread job; make it a policy per
   workload.

**Weak answer and red flags.** "The scheduler knows the network topology."

**Chapter:** [H6](../08-ai-gpu-infra/06-scheduling-gpus.md).

</details>

---

### GPU-31 A gang job's pods are Pending with no scheduling events. Why?

`SRE · senior · troubleshooting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The quorum stage of gang scheduling.

**Strong spoken answer.** The scheduler has not tried yet. Gang pods are held before the queue until the PodGroup
exists and at least `minCount` pods have been created. In the lab three of four pods had no scheduling condition at
all. So I check that the PodGroup exists, that the controller created every pod, and that `minCount` is not larger
than the job. If the pods have been tried, the PodGroup's `PodGroupInitiallyScheduled=False` message says why, for
example `minCount (8) cannot be satisfied`.

**Follow-up chain.**

1. *And if the feature gate is off?* The `schedulingGroup` field is not available at all.

**Weak answer and red flags.** Restarting the scheduler.

**Chapter:** [H6](../08-ai-gpu-infra/06-scheduling-gpus.md).

</details>

---

### GPU-32 How do you get GPU capacity in the cloud at all?

`Platform, Infra · senior · capacity`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing that GPU capacity is bought, not assumed.

**Strong spoken answer.** There are four ways, each with a catch. On-demand works if the region has stock and your
quota allows it; AWS counts On-Demand quota in vCPUs, and one `p5.48xlarge` is 192 of them. Reservations and
commitments guarantee capacity or a discount for years, and you pay when idle. Time-boxed blocks such as AWS
Capacity Blocks reserve instances for days or weeks, booked up to eight weeks ahead. Spot is cheap and revocable. I
plan a baseline on commitments, bursts on blocks or on-demand, tolerant work on spot, and file quota requests weeks
ahead.

**Follow-up chain.**

1. *What if a region has no stock?* Other zones and regions, another instance generation, or a block booked ahead.

**Weak answer and red flags.** "Just launch more instances."

**Chapter:** [H8](../08-ai-gpu-infra/08-cloud-gpu-infrastructure.md).

</details>

---

### GPU-33 What does a million tokens cost on an H100?

`ML platform · senior · cost`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Unit economics from first principles.

**Strong spoken answer.** It depends on the price per GPU-hour, divided by tokens per hour. For decode the tokens are
bounded by memory bandwidth over model bytes, times batch. An 8B FP16 model reads 16 GB per step, so an H100 at
3.35 TB/s tops out near 209 tokens/s at batch 1. At $5.97 per GPU-hour, the AWS Capacity Block price I fetched, that
is about $7.92 per million tokens. At batch 64 the bound is 13,400 tokens/s, about 12 cents. Those are floors: real
stacks also read the KV cache, run attention and idle between requests, so I'd measure tokens per GPU-hour on the
real service.

**Follow-up chain.**

1. *Biggest lever?* Batching (64 times here), then precision (FP8 halves bytes), then price (spot about 2.6 times).

**Weak answer and red flags.** Quoting a number without a batch size or utilisation.

**Chapter:** [H8](../08-ai-gpu-infra/08-cloud-gpu-infrastructure.md).

</details>

---

### GPU-34 When is spot viable for GPU workloads?

`SRE, Platform · senior · spot`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** A quantitative answer, not "for fault-tolerant work".

**Strong spoken answer.** When the work lost to interruptions leaves spot cheaper than the alternative. Each
interruption loses about half a checkpoint interval plus restart time. With Azure's H100 spot at 18.5% of
pay-as-you-go, a single-node job with hourly checkpoints stays cheaper on spot even at about one interruption per
hour. A synchronous job stops when any node goes, though. At 128 nodes the break-even is one interruption per node
every ~118 hours. So spot suits inference replicas, batch jobs and checkpointed small jobs, not large synchronous
training. Notice is short: two minutes on AWS, up to 30 seconds on Azure.

**Follow-up chain.**

1. *What does the AWS Spot Advisor say about GPUs?* On the day I fetched it, `p5.48xlarge` was in the <5%
   interruption band with 57% savings; `g6.xlarge` was >20%.

**Weak answer and red flags.** Ignoring node count, or assuming 8-GPU spot capacity is available.

**Chapter:** [H8](../08-ai-gpu-infra/08-cloud-gpu-infrastructure.md).

</details>

---

### GPU-35 Which instance family for training, which for inference?

`Infra · fundamental · instances`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Matching hardware to workload shape.

**Strong spoken answer.** Training needs many GPUs talking fast: 8-GPU instances with NVSwitch inside and RDMA
between, like AWS `p5.48xlarge` (8 × H100, 3,200 Gbps EFA) or H200 versions with more memory. Inference is priced per
token and needs memory for the model and its KV cache, so I pick the smallest GPU that fits with a good batch: L40S or
L4 instances (`g6e`, `g6`), even fractional L4s for small models. Large models that don't fit one GPU go back to the
8-GPU instances.

**Follow-up chain.**

1. *Why not train on L4s?* Little memory per GPU and slow links between them: collectives dominate (H9).

**Weak answer and red flags.** "Always the newest GPU."

**Chapter:** [H8](../08-ai-gpu-infra/08-cloud-gpu-infrastructure.md).

</details>

---

### GPU-36 Is a 3-year GPU reservation a good deal?

`Platform · staff · cost`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Commitments as a utilisation bet.

**Strong spoken answer.** Only for capacity you will keep busy. On Azure, a 3-year reservation for an 8×H100 VM was
56% below pay-as-you-go on the day I checked, about $5.40 per GPU-hour. It is paid whether used or not, though, and it
locks you to one GPU generation for three years. I size reservations to the measured baseline, the utilisation floor
over a quarter. Peaks go on blocks or on-demand. Before signing, I compare against shorter terms and against how fast
newer GPUs make per-token cost fall.

**Follow-up chain.**

1. *Break-even utilisation?* The reserved price divided by the on-demand price: 44% busy for the 3-year term here,
   computed.

**Weak answer and red flags.** "It's half price."

**Chapter:** [H8](../08-ai-gpu-infra/08-cloud-gpu-infrastructure.md).

</details>

---

### GPU-37 GPU utilisation during training is 35%. How do you find out why?

`ML platform, SRE · senior · training I/O`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Separating compute from everything else on the step's critical path.

**Strong spoken answer.** I time the step with data already on the GPU and compare it with the real step. If the gap
is input, it's data starvation. In my lab a 43 ms GPU-only step took 118 to 133 ms with one DataLoader worker, about
35% busy, and about 90% with four workers. Otherwise I look at gradient exchange that doesn't overlap compute (per-rank
timing, NCCL bus bandwidth) and at blocking checkpoints, which show up as periodic stalls. The fixes are, in turn:
workers, pinned memory and preprocessed shards; bucketing and overlap; async checkpoints.

**Follow-up chain.**

1. *More workers didn't help.* In the lab, 16 workers without pinned memory were slower than 4; pinned memory fixed
   it. Profile CPU contention and copies.

**Weak answer and red flags.** "Buy faster GPUs."

**Chapter:** [H9](../08-ai-gpu-infra/09-storage-networking-training.md).

</details>

---

### GPU-38 How often should a large training job checkpoint?

`ML platform · senior · checkpointing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** A quantitative interval, not a habit.

**Strong spoken answer.** Use Young's approximation: interval ≈ √(2 × checkpoint cost × job MTBF), where the job MTBF
is the node MTBF divided by the node count. A 3 GiB checkpoint cost 3.3 s blocking in my lab. At an 8-hour job MTBF
that gives about 7 minutes and 0.75% overhead. Cutting the cost (staging to CPU and writing in the background blocked
only 1.2 to 1.4 s) shortens the interval at the same overhead. Large jobs end up checkpointing every few minutes,
asynchronously and sharded.

**Follow-up chain.**

1. *Where do checkpoints go?* Local NVMe first, then durable storage, so the stall is the local write.

**Weak answer and red flags.** "Every hour" or "every epoch" without reference to failure rates.

**Chapter:** [H9](../08-ai-gpu-infra/09-storage-networking-training.md).

</details>

---

### GPU-39 What network traffic does an all-reduce create?

`Infra · senior · collectives`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The 2(n−1)/n rule and its consequences.

**Strong spoken answer.** A ring all-reduce is a reduce-scatter then an all-gather. Each rank sends and receives
2(n−1)/n times the buffer, approaching twice the gradient size, every step, all ranks at once. I measured it with
gloo on loopback: 1.0, 1.5 and 1.75 times 64 MiB per rank for 2, 4 and 8 ranks, within 0.1% of the formula. So the
time depends on per-rank bandwidth more than on the number of ranks. The slowest link or NIC sets the pace for the
whole job, which is why rail-optimised fabrics, RDMA and topology-aware placement matter.

**Follow-up chain.**

1. *How does NCCL choose?* By topology: ring, tree, CollNet, NVLink SHARP (NVLS), PAT; `NCCL_ALGO` restricts it.

**Weak answer and red flags.** "Each GPU sends its gradients to every other GPU."

**Chapter:** [H9](../08-ai-gpu-infra/09-storage-networking-training.md).

</details>

---

### GPU-40 What are GPUDirect RDMA and GPUDirect Storage?

`Infra · fundamental · interconnect`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The CPU-bypass data paths.

**Strong spoken answer.** GPUDirect RDMA gives a third-party PCIe device, typically an RDMA NIC, a direct path to GPU
memory, so inter-node transfers skip host memory. It needs the NIC and GPU under the same PCIe root complex, which is
why server topology matters. GPUDirect Storage gives a DMA path between storage and GPU memory without a bounce buffer
in CPU memory, relieving CPU and system bandwidth for data loading and checkpoints.

**Follow-up chain.**

1. *How do you check the topology?* `nvidia-smi topo -m` shows GPU, NIC and CPU relationships (H1).

**Weak answer and red flags.** Confusing GPUDirect with NVLink.

**Chapter:** [H9](../08-ai-gpu-infra/09-storage-networking-training.md).

</details>

---

### GPU-41 An NCCL job hangs at start on a new cluster. What do you check?

`SRE · senior · NCCL`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Practical NCCL debugging.

**Strong spoken answer.** Turn on `NCCL_DEBUG=INFO` and read which interfaces and transports NCCL picked. Common
causes: the wrong network interface, fixed with `NCCL_SOCKET_IFNAME`. Blocked ports between nodes. RDMA devices not
visible in the container, so check `NCCL_IB_HCA` and the device plugin's RDMA resources. Mismatched NCCL versions
across ranks. Or one rank never starting, for example a pod not scheduled because the job wasn't gang-scheduled. Then
I check for a single slow or failing node with per-rank logs.

**Follow-up chain.**

1. *It starts but is slow.* Compare bus bandwidth with the link speed; look for a straggler or a congested port.

**Weak answer and red flags.** Restarting the job repeatedly without logs.

**Chapter:** [H9](../08-ai-gpu-infra/09-storage-networking-training.md).

</details>

---

### GPU-42 Which Xids mean you should take the GPU out of service?

`SRE · senior · Xid`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Using NVIDIA's catalog instead of folklore.

**Strong spoken answer.** NVIDIA's Xid catalog gives an action per code. 79, the GPU fell off the bus, goes straight
to support. 64, a failed row remap, means reset and contact support. 48, an uncorrectable ECC error, means drain and
reset if 63 or 64 follows, and support if it keeps recurring. 95, an uncontained error, needs a GPU reset; 94 is
contained, so only the application restarts. 92, many single-bit errors, is a support case. 13, 31, 43 and 45 are
usually the application. The replacement decision itself is NVIDIA's field diagnostic, for example the
row-remapping failure flag.

**Follow-up chain.**

1. *Where do you see Xids?* The kernel log: `NVRM: Xid` in the journal or syslog, preceded by the GPU's UUID.

**Weak answer and red flags.** "Any Xid, replace the card."

**Chapter:** [H10](../08-ai-gpu-infra/10-gpu-failures-remediation.md).

</details>

---

### GPU-43 How do you find a straggler in a large training job?

`SRE, ML platform · senior · stragglers`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing that step time hides the culprit.

**Strong spoken answer.** Every rank waits for the slowest at each all-reduce, so all step times look the same. In
my lab eight ranks all showed 85 ms while one did 80 ms of compute and the rest 40. I compare per-rank compute
time, or equivalently wait time: the straggler waits least. Then I look at that rank's GPU clocks and throttle
reasons, its NIC and link, other load on its host, and its data loading. Then I replace the node or fix the cause.

**Follow-up chain.**

1. *Common causes?* A power- or thermally-throttled GPU, a degraded NVLink or NIC, a noisy neighbour, a slow input
   pipeline on one rank.

**Weak answer and red flags.** "Look for the node with the highest step time."

**Chapter:** [H10](../08-ai-gpu-infra/10-gpu-failures-remediation.md).

</details>

---

### GPU-44 How do you drain a bad GPU node without killing a week-long job?

`Platform · senior · remediation`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Coordinating maintenance with long-running work.

**Strong spoken answer.** Cordon first, so nothing new lands while running work continues. The job runs under a
PodDisruptionBudget that allows no disruptions, so a drain is refused; I measured `Cannot evict pod as it would
violate the pod's disruption budget`, with all workers still running. The job is told to checkpoint, then the budget
is relaxed and the drain goes through. The scheduler restarts the job from its checkpoint on healthy nodes. With DRA
the same works per GPU through device taints. Then reset, validate with DCGM, and uncordon.

**Follow-up chain.**

1. *And if the GPU is failing fast?* Then the checkpoint you have is the one you restart from; the interval was
   chosen for that (H9).

**Weak answer and red flags.** `kubectl drain --force`.

**Chapter:** [H10](../08-ai-gpu-infra/10-gpu-failures-remediation.md).

</details>

---

### GPU-45 What does GPU throttling look like and how do you tell the causes apart?

`SRE · fundamental · throttling`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Reading clock event reasons.

**Strong spoken answer.** The SM clock sits below its maximum and `nvidia-smi` names the reason. `sw_power_cap` means
the GPU is at its power limit. Thermal slowdown, `hw_slowdown` or power-brake reasons point at cooling or power
delivery. Under a full load my laptop GPU ran at about 2,400 of 3,105 MHz with the power-cap reason active in every
sample and no thermal reason. In a synchronous job, a throttled GPU becomes a straggler for everyone, so these
reasons go on the dashboards.

**Follow-up chain.**

1. *Which is a hardware ticket?* Hardware thermal or power-brake slowdown on one GPU among identical peers.

**Weak answer and red flags.** "Utilisation is 100%, so it's fine."

**Chapter:** [H10](../08-ai-gpu-infra/10-gpu-failures-remediation.md).

</details>

---

### GPU-46 What is row remapping and when does it lead to an RMA?

`Infra · senior · memory errors`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Modern GPU memory-error handling.

**Strong spoken answer.** From Ampere on, each DRAM bank has spare rows. The row remapper swaps degraded rows for
spares in hardware, up to 512 remappings, and the change takes effect after a GPU reset. That's Xid 63, a deferred
reset. It replaced page retirement, which allowed 64. The RMA decision is the field diagnostic's: the row-remapping
failure flag must be set and validated, for example when a bank that already has eight uncorrectable rows remapped
needs another. `nvidia-smi` shows it as `remapped_rows.failure`.

**Follow-up chain.**

1. *And error containment?* From Ampere, most uncorrectable errors only kill the application that hit them (Xid 94);
   uncontained ones (95) need a reset.

**Weak answer and red flags.** "ECC means the GPU is broken."

**Chapter:** [H10](../08-ai-gpu-infra/10-gpu-failures-remediation.md).

</details>

---

### GPU-47 What happens in one step of data-parallel training?

`ML platform, SRE · fundamental · distributed training`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Whether you know where workers wait for each other.

**Strong spoken answer.** Each worker has a full copy of the model and its own slice of the batch. The forward pass is local. During the
backward pass, DDP all-reduces gradients in buckets as they become ready, so every worker ends with the average. Then each
applies the same update, and the copies stay equal. The all-reduce is the meeting point: nobody finishes it until everybody
has joined. That is why one slow or missing worker stops the job.

**Follow-up chain.**

1. *Is the averaged gradient the same as with one big batch?* Yes, to rounding: the H19 lab measured a difference of 2.2e-8.

**Weak answer and red flags.** "The workers train separately and the results are merged at the end."

**Chapter:** [H19](../08-ai-gpu-infra/19-distributed-training.md).

</details>

---

### GPU-48 What does `torchrun` do when a worker fails, and what does it not do?

`ML platform, SRE · senior · torchrun`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing the limits of the launcher you rely on.

**Strong spoken answer.** An agent on each node starts the workers, gives them rank and world size, and watches the processes. If one exits, it stops
all of them and starts the group again, up to `--max-restarts`. It does not save or load checkpoints; the script does.
It does not notice a worker that is alive and stuck. And a lost node is the scheduler's job to replace. I would also test the
restart: in the H20 lab, with gloo on one node and default settings, 0 of 10 restarts worked until each attempt had its own store.

**Follow-up chain.**

1. *How do you make it react to a hang?* Turn the hang into an exit: a collective timeout, or a watchdog that kills the worker it names.

**Weak answer and red flags.** "It handles fault tolerance."

**Chapter:** [H19](../08-ai-gpu-infra/19-distributed-training.md), [H20](../08-ai-gpu-infra/20-worker-failure-recovery.md).

</details>

---

### GPU-49 Seven ranks log a collective timeout and one logs nothing. Which node do you look at?

`SRE · senior · hangs`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Not being misled by the loudest evidence.

**Strong spoken answer.** The silent one. The seven are inside the all-reduce, waiting, so they are the ones whose timeout fires. I confirm it with the
step and phase of each rank, or stack dumps: seven in the collective and one somewhere else. Then I look at that worker's
process state, its stack, its node's kernel log for Xids, and disk and memory. If all eight are in the collective, no worker
is the suspect, and I turn to the network.

**Follow-up chain.**

1. *The silent rank's heartbeat is fresh. Is it healthy?* Not necessarily. The heartbeat thread can run while the training thread is blocked, so a heartbeat should carry the step and phase.

**Weak answer and red flags.** "I would replace the nodes that report errors."

**Chapter:** [H20](../08-ai-gpu-infra/20-worker-failure-recovery.md).

</details>

---

### GPU-50 How should a training job write and choose its checkpoints?

`ML platform, SRE · senior · checkpoints`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Recovery that works when the failure happens during the save.

**Strong spoken answer.** Write to a temporary name, flush, rename, and record a checksum, so the final name only appears when the content is complete.
Keep several. On restore, take the newest one that passes its check, and let one rank choose for all. Save the optimiser state, the step
and the data position as well as the weights. In the H20 lab, a save cut off under its final name made every restart fail. A
restore without optimiser state ran cleanly and produced a different model.

**Follow-up chain.**

1. *How often?* Young's formula: the square root of twice the save time multiplied by the time between failures.

**Weak answer and red flags.** "We save every epoch and load the latest."

**Chapter:** [H20](../08-ai-gpu-infra/20-worker-failure-recovery.md).

</details>

---

### GPU-51 Job success rate on your training platform is 77%. Is the platform bad?

`SRE · senior · SLOs`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Choosing a denominator that measures the service.

**Strong spoken answer.** I can't tell yet. That number includes typos, crashes in users' code and cancelled jobs. I'd classify each failure as invalid
configuration, user code, cancelled, preempted or infrastructure, and count unknown against us. Platform reliability is successes divided by
successes plus our failures. In the H21 simulation the naive rate was 77% while the platform was above 99.9%. I'd split it by job
size, because large jobs take most of the interruptions. I'd still watch user failures: a sudden rise often follows our own release.

**Follow-up chain.**

1. *How do you tell user code from infrastructure?* Does it fail at the same step on another node? Did neighbours fail at the same time?

**Weak answer and red flags.** "We need to get success rate to 99%."

**Chapter:** [H21](../08-ai-gpu-infra/21-training-slos-fine-tuning.md).

</details>

---

### GPU-52 What does LoRA change for the team that runs the platform?

`ML platform · senior · fine-tuning`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Linking a training method to operations.

**Strong spoken answer.** The base model is frozen and only small matrices are trained. So checkpoints and gradients shrink a lot: 24 times in the H21 lab. Saving
stops being a bottleneck, jobs are shorter, and many customers can share one loaded base model. What does not shrink is the pass
through the base model, or the memory for its weights. An adapter is also useless without the exact base, so I store its digest with it.

**Follow-up chain.**

1. *Merge or keep the adapter separate when serving?* Merge for one busy variant; keep it separate to serve many variants from one base.

**Weak answer and red flags.** "LoRA makes everything 24 times cheaper."

**Chapter:** [H21](../08-ai-gpu-infra/21-training-slos-fine-tuning.md).

</details>
