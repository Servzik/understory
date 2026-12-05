# H5 Sharing GPUs: time-slicing, MIG, MPS, vGPU

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [H3](03-gpus-in-kubernetes.md) (device plugins), [H4](04-dynamic-resource-allocation.md)
(partitionable devices and consumable capacity).

**Progress**

- [ ] I can state what each sharing method isolates: compute, memory capacity, memory bandwidth, faults
- [ ] I can explain what time-slicing `replicas` mean to the scheduler and to the hardware
- [ ] I can pick a sharing method for a workload with a decision table
- [ ] I can describe how MIG profiles are named and applied in Kubernetes

## Why this exists

A GPU that one small inference service uses at 10% is the most expensive idle hardware in the cluster, so every GPU
platform is asked to share. Interviewers then ask:

- What isolation does time-slicing lack?
- When MIG, when MPS?
- What do `replicas` mean for scheduling?

The answers differ in what is shared: time on the whole GPU (time-slicing), the GPU's execution resources at the same
time (MPS), or fixed hardware slices (MIG). vGPU does the same for virtual machines. This chapter measures
time-slicing on the authoring machine's GPU, between processes and between Kubernetes pods, and covers MIG, MPS and
vGPU from NVIDIA's documentation: they need data-centre GPUs, Linux or a hypervisor. Lab:
`labs/16-simulated-gpu/run-h5.sh`, runs 1 and 2 on 2026-12-05.

## Mental model

```text
                 shares                    isolates                          scheduler sees
 time-slicing    whole GPU, in turns       nothing: memory, faults shared    N replicas of one GPU
 MPS             SMs at the same time      address spaces; limits on SMs     N replicas, each limited
                                           and memory per client; faults
                                           reach every client of the GPU
 MIG             fixed slices of SMs,      compute, memory capacity and      one device per MIG instance
                 memory, cache, engines    bandwidth, faults (in hardware)   (nvidia.com/gpu or mig-<profile>)
 vGPU            GPU between VMs           per VM; time-sliced or MIG-backed one GPU per VM (hypervisor)
```

The scheduler's view is always "a device"; what that device guarantees is decided below Kubernetes.

## How it actually works

### Time-slicing (documentation)

CUDA already time-slices: several processes can use one GPU, and the GPU switches between their contexts. NVIDIA's
device plugin turns this into scheduling by advertising each GPU several times: with `replicas: 4`, a one-GPU node
shows `nvidia.com/gpu: 4`. The documentation is blunt about the limits:

- there is no memory or fault isolation between replicas (GPU Operator documentation); the device plugin README says
  each workload runs in the same fault domain as the others;
- a request for more than one replica does **not** give a proportional share of compute: it only says the pod gets
  access to a shared GPU. `failRequestsGreaterThanOne: true` makes such requests fail at admission to stop the
  misunderstanding;
- `renameByDefault: true` advertises `nvidia.com/gpu.shared` instead; otherwise the product label gets a `-SHARED`
  suffix and `nvidia.com/gpu.replicas` records the factor, so pods can choose shared or exclusive GPUs by selector;
- DCGM Exporter cannot attribute metrics to containers when time-slicing is on, and the sharing method applies to
  every GPU on a node.

The GPU Operator's sample configuration (not run here; the lab uses the handbook's plugin with `--count=4`, which
advertises one GPU four times the same way):

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: time-slicing-config
data:
  any: |-
    version: v1
    flags:
      migStrategy: none
    sharing:
      timeSlicing:
        renameByDefault: false
        failRequestsGreaterThanOne: false
        resources:
          - name: nvidia.com/gpu
            replicas: 4
```

### Measured: time-slicing between processes

The workload is `h5_share.py`: a hand-written PTX kernel run through the CUDA driver API, 288 blocks of 256 threads
(8 per SM on 36 SMs) each doing a chain of 6 million fused multiply-adds. At 83 ms per launch that is about 10.7
TFLOPS of FP32 (computed: 73,728 threads × 6 million FMAs × 2 FLOPs ÷ 0.083 s), more than H1's FP32 matrix multiply reached,
so one process alone keeps every SM busy. Several processes started the
same kernel at the same moment (runs 1 and 2 of the final script):

| Processes | Median launch per process | Against alone | All launches per second | Against one process alone |
|---|---|---|---|---|
| 1 | 83 ms | 1x | 12.0 to 12.1 | 100% |
| 2 | 204 to 206 ms | 2.5x | 9.6 to 9.7 | 80% |
| 4 | 420 to 431 ms | 5.1x | 9.3 to 9.4 | 78% |

Two things follow. Each process gets an equal share: nobody is starved, and nobody is protected. And sharing a
saturated GPU **lost about a fifth of its throughput**: two processes each took 2.5 times as long, not twice. The
likely cause is the cost of switching contexts (inferred; not measured separately). On this machine the switching is
done by Windows' GPU scheduler under WSL 2, so the size of the loss is specific to this platform; the direction is the
point. Time-slicing helps when workloads leave the GPU idle, not when each would fill it.

### Measured: memory and faults

**Memory.** One process allocated 6 GiB of the 8 GiB card and wrote it; a second then allocated 4 GiB:

| | Allocated | Free memory it saw before allocating | First write of its 4 GiB |
|---|---|---|---|
| Second process alone | 4 GiB | 7,054 MiB | 42.9 and 43.1 GB/s |
| Second process next to the 6 GiB neighbour | 4 GiB, no error | 7,054 MiB | 10.5 and 10.6 GB/s |

Nothing limited the second process. On this platform the allocation even succeeded beyond physical memory, because
Windows' video memory manager pages GPU memory; on a Linux node the same request would be expected to fail with an
out-of-memory error instead (not measured here). Either way the neighbour decides how much memory, and how fast
memory, you get: the first write was about 4 times slower. The free memory the second process saw
before allocating did not reflect the neighbour either. That is the missing memory isolation of time-slicing.

**Faults.** While one process ran 40 launches, another launched a kernel that writes to address 0. Measured: the
faulting process got `CUDA_ERROR_ILLEGAL_ADDRESS` at synchronisation, and every later call in it returned the same
error (a sticky error: the context is unusable). The other process finished all 40 launches with normal times. So on
this platform, separate CUDA contexts contained an illegal-address fault. That fits NVIDIA's description of a GPU
context as fault-isolated, and is narrower than the device plugin README's warning that time-sliced workloads share a
fault domain. Read the README as the safe assumption for production: fatal errors that reset or take down the GPU
(H10) affect everyone on it, and this lab tested only one kind of fault.

### Measured: replicas in Kubernetes

The H3 cluster with the plugin at `--count=4`: the node advertised capacity and allocatable 4 for one GPU.

- Four pods with one replica each started the kernel together: each launch took 429 to 433 ms, the same as four
  processes. A fifth pod was Pending: `Insufficient nvidia.com/gpu`.
- Two 1-replica pods and one 2-replica pod started together: the 2-replica pod got two device IDs, and its launches
  took the same time as the others' (312 to 323 ms each, within 1% of each other in each run): two replicas bought no extra GPU time, exactly as NVIDIA's
  documentation warns.

So `replicas` are a scheduling quota (at most four pods on this GPU), not a resource guarantee.

### MPS (documentation)

The Multi-Process Service runs one server per GPU that all client processes go through, so kernels from different
processes run **at the same time** on different SMs instead of taking turns. NVIDIA recommends it when each process
leaves the GPU underused, for example kernels with few blocks.

- **Limits:** a client can be limited to a share of the GPU's threads (`CUDA_MPS_ACTIVE_THREAD_PERCENTAGE`, or SM
  counts through the programmatic interface) and to a device memory limit (`CUDA_MPS_PINNED_DEVICE_MEM_LIMIT`). Thread
  limits cap usage; they do not reserve SMs.
- **Faults:** clients have isolated address spaces, but a fatal GPU fault in one client is reported to every client
  on that GPU, which must exit before the server recovers. One bad client restarts its neighbours.
- **Platform:** Linux and QNX only; tools such as `nvidia-smi` attribute all client work to the server process.
- **Kubernetes:** NVIDIA's device plugin supports MPS sharing as experimental (since v0.15.0), with replicas each
  limited to an equal fraction of memory and compute; not on MIG-enabled GPUs, and mutually exclusive with
  time-slicing.

Not measured: MPS needs a Linux host.

### MIG (documentation)

Multi-Instance GPU partitions a GPU in hardware, from the Ampere generation on (compute capability 8.0 or later):
A100, A30, H100, H200, H20, B200, GB200, B300 and some RTX PRO Blackwell cards, up to seven instances (four or two on
some models). It is not available on consumer GeForce cards such as the authoring machine's.

- **Slices.** A GPU has 8 memory slices (each about an eighth of memory capacity and bandwidth, with its memory
  controllers and cache) and 7 SM slices. A **GPU instance** combines slices and has its own memory path: dedicated
  L2 banks, memory controllers and DRAM bandwidth. NVIDIA says this gives predictable throughput and latency even when
  neighbours thrash their caches. A GPU instance can be split further into **compute instances** that share its
  memory.
- **Profiles.** Names are `<SM slices>g.<memory>gb`. On an H100 80GB: `1g.10gb` (7 instances), `1g.20gb` (4),
  `2g.20gb` (3), `3g.40gb` (2), `4g.40gb` (1), `7g.80gb` (1). You can mix profiles as long as slices remain, and
  placement is not arbitrary.
- **In Kubernetes** with the GPU Operator: choose a MIG strategy at install. `single` exposes every MIG device as
  `nvidia.com/gpu` and requires every GPU on the node to use the same profile, or the product label becomes
  `...-MIG-INVALID`. `mixed` exposes per-profile resources such as `nvidia.com/mig-1g.10gb`. Then label the node, for
  example `nvidia.com/mig.config=all-1g.10gb`. MIG Manager applies the layout, terminating GPU pods on the node first,
  and reports `nvidia.com/mig.config.state`. Some environments need a reboot (`WITH_REBOOT`).

MIG and time-slicing combine: time-slicing can share a MIG instance.

### vGPU (documentation)

NVIDIA vGPU shares a GPU between virtual machines through a hypervisor manager and requires licences from the NVIDIA
License System. vGPU types are time-sliced or MIG-backed, and the scheduling behaviour of time-sliced vGPUs can be
changed (for example to a fixed share). It is the answer when tenants get VMs, not containers. MIG is supported
under vGPU while keeping vGPU's isolation.

### Choosing

| Need | Choose | Because |
|---|---|---|
| Many small, trusted, bursty workloads (notebooks, dev, light inference) | Time-slicing | Cheap, any GPU; no isolation, so trust and headroom matter |
| Cooperative processes that each underuse the GPU, one team | MPS | True concurrency, per-client limits; shared fault fate |
| Untrusted tenants or latency SLOs on one GPU | MIG | Hardware isolation of compute, memory and bandwidth |
| VMs as the tenancy boundary | vGPU (time-sliced or MIG-backed) | Hypervisor isolation, licensed |
| Several workloads that each fill the GPU | Don't share | Sharing lost about 20% of throughput in the lab |
| Scheduler-visible fractions | MIG profiles, or DRA partitions and capacity (H4) | Counts the scheduler can reason about |

## Hands-on

```bash
bash labs/16-simulated-gpu/run-h5.sh          # Docker Desktop with GPU support, kind; about 6 minutes
KEEP=1 bash labs/16-simulated-gpu/run-h5.sh   # keep the cluster h5
```

Exercises:

1. Make the kernel smaller (fewer blocks: change `grid = sms * 8` to `sms // 4`) and repeat Part 2. Does sharing now
   add throughput? This is the case MPS exists for.
2. Run Part 4 with the spinning process started after the fault. Does a new context on the same GPU work?
3. With `KEEP=1`, start eight pods with the 4-replica plugin. How many run, and how long does each launch take?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Latency of one service jumps when another deploys | Time-sliced neighbour saturating the GPU | Separate GPUs or MIG for latency-sensitive services |
| Out-of-memory in one pod while its own usage is small | A neighbour on the same time-sliced GPU took the memory | Per-pod memory limits only exist with MPS or MIG |
| A pod asked for 2 replicas and is no faster | Replicas are access, not share | `failRequestsGreaterThanOne: true` |
| All MPS clients die together | A fatal fault in one client is reported to all | MIG for isolation; restart policy for clients |
| GPU pods terminated on a node | MIG Manager reconfiguring after a `mig.config` change | Drain first; change MIG layouts in maintenance windows |
| `...-MIG-INVALID` product label | `single` strategy with mixed or partial MIG | Use `mixed`, or the same profile on every GPU |
| Per-container GPU metrics missing | DCGM Exporter cannot attribute time-sliced usage | Accept node-level metrics, or use MIG |

## Trade-offs and alternatives

| Method | Isolation | Overhead and limits | Hardware |
|---|---|---|---|
| Time-slicing | None for memory; faults depend on kind | Context switching (about 20% lost here when saturated) | Any |
| MPS | Address spaces; thread and memory limits; shared fault fate | One server per GPU, Linux only, experimental in the device plugin | Volta or later for the documented limits and containment |
| MIG | Hardware: SMs, memory, L2, bandwidth, faults | Fixed profiles; reconfiguration evicts pods | A100, H100, H200, B200 and similar |
| vGPU | Per VM | Licensing, hypervisor | Supported data-centre GPUs |
| DRA partitions and capacity (H4) | Whatever the driver enforces | Beta in v1.37 | Driver-dependent |

## Production and senior notes

- **Share by workload class, per node pool.** The sharing method applies to every GPU on a node, so pools such as
  "exclusive", "time-sliced x4" and "MIG 1g.10gb" are the unit of design.
- **Treat time-slicing as trust-based.** No memory isolation means one tenant's leak becomes another's out-of-memory.
  Keep it for one team's dev and notebook pools.
- **Use replicas as a density cap.** They bound how many pods share a GPU, nothing more; set `failRequestsGreaterThanOne`.
- **MIG layouts are capacity planning.** Profiles are fixed and changing them drains the node; pick a few standard
  layouts and route workloads by resource name.
- **Measure utilisation before sharing.** Sharing a GPU that is already busy loses throughput (measured); sharing an
  idle one is where the savings are.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Time-slicing gives each pod a quarter of the GPU." | It gives each a turn; memory is unlimited and shared (measured). |
| "Requesting 2 replicas doubles my share." | Measured: same launch time as 1-replica pods. |
| "Sharing a busy GPU is free." | Two saturating processes lost about 20% of total throughput (measured, WSL 2). |
| "MPS isolates faults." | A fatal fault reaches every client on that GPU. |
| "MIG works on any modern NVIDIA GPU." | Data-centre Ampere and later (and some RTX PRO Blackwell); not GeForce. |
| "MIG strategy enables MIG." | It only controls how MIG devices are advertised; MIG Manager applies a layout. |

## Interview section

### Say it out loud (about 60 seconds)

> There are three ways to share a GPU below Kubernetes. Time-slicing gives processes turns on the whole GPU; the
> device plugin advertises each GPU as N replicas, which is a density cap, not a guarantee. I measured it on a real
> GPU: two processes running a saturating kernel each took 2.5 times as long, so about a fifth of the throughput went
> to switching. A neighbour's 6 GiB allocation went unchecked and slowed my writes about 4 times. A 2-replica pod got no
> more time than a 1-replica pod. MPS runs clients concurrently through one server with per-client thread and memory
> limits, but a fatal fault reaches every client. MIG cuts an A100 or H100 into up to seven hardware instances with
> their own SMs, memory, cache and bandwidth, which is the only option with real isolation. vGPU does the same for VMs.
> I pick time-slicing for trusted bursty work and MIG for tenants or SLOs. I don't share GPUs that are already full.

### Fundamental

**Q1. What isolation does time-slicing lack?** Memory capacity and bandwidth, and per-workload fault containment as
NVIDIA documents it. Compute is shared in turns, with no guaranteed share.

**Q2. What do `replicas: 4` mean to the scheduler?** The node advertises four `nvidia.com/gpu` per physical GPU, so
up to four pods land on it. Nothing in the hardware changes.

### Senior

**Q3. When MIG and when MPS?** MIG when isolation matters (untrusted tenants, latency SLOs, memory guarantees) and the
GPUs support it. MPS when one team's processes each underuse the GPU and benefit from running concurrently, on Linux,
accepting shared fault fate.

**Q4. A team's inference latency doubles every afternoon. The GPU is time-sliced with a notebook pool. What do you
do?** Confirm with per-GPU utilisation and the neighbours' schedules. Move the service to an exclusive or MIG pool.
Set `failRequestsGreaterThanOne` and lower replicas on the notebook pool, and add node-pool separation by label.

### Staff

**Q5. Design GPU sharing for an internal platform with training, batch inference, online inference and notebooks.**
Training exclusive, whole GPUs, gang-scheduled. Online inference on MIG profiles sized to the model, or exclusive
GPUs for large models. Batch inference exclusive or MPS within one team. Notebooks time-sliced with a replica cap and
idle culling. Pools are labelled and tainted per method, quotas are counted in each pool's resource names, and
utilisation dashboards drive layout changes.

## One-screen cheat sheet

| | |
|---|---|
| Time-slicing | turns on whole GPU; `replicas: N` → N× `nvidia.com/gpu`; no memory/fault isolation; `-SHARED`, `.replicas` labels |
| Measured | 2 procs: 2.5x each, 80% throughput; 4 procs: 5.1x, 78%; neighbour 6 GiB → writes ~4x slower; 2 replicas = same time |
| MPS | concurrent clients via server; `CUDA_MPS_ACTIVE_THREAD_PERCENTAGE`, `CUDA_MPS_PINNED_DEVICE_MEM_LIMIT`; fatal fault hits all; Linux |
| MIG | Ampere+ data centre; 7 SM slices, 8 memory slices; H100 80GB: 1g.10gb ×7, 2g.20gb ×3, 3g.40gb ×2, 7g.80gb |
| MIG in K8s | strategy single (`nvidia.com/gpu`) / mixed (`nvidia.com/mig-1g.10gb`); label `nvidia.com/mig.config` |
| vGPU | VMs via hypervisor; licensed; time-sliced or MIG-backed |
| Choose | trusted bursty → time-slice; one team, underused → MPS; tenants/SLO → MIG; VMs → vGPU; full GPUs → don't share |

## Self-check

1. Why did two processes each take 2.5 times as long, not twice?
2. What did the 2-replica pod show, and which setting would have rejected it?
3. Why might the lab's fault result differ from the device plugin README's warning?

<details markdown="1"><summary>Answers</summary>

1. Switching between contexts cost time (inferred): total throughput fell to about 80% of one process alone.
2. Two device IDs but no more GPU time than 1-replica pods. `failRequestsGreaterThanOne: true` fails such requests at
   admission.
3. The lab tested one kind of fault (an illegal address in one context) on WSL 2, which the other context survived.
   Faults that take down or reset the GPU affect every workload on it, and the README states the conservative
   assumption.

</details>

## Sources

- NVIDIA GPU Operator: Time-Slicing GPUs in Kubernetes (isolation, replicas, labels, `renameByDefault`,
  `failRequestsGreaterThanOne`, limitations).
  <https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/gpu-sharing.html>
- NVIDIA GPU Operator: GPU Operator with MIG (strategies, MIG Manager, `nvidia.com/mig.config`).
  <https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/gpu-operator-mig.html>
- NVIDIA k8s-device-plugin README (shared access: time-slicing and MPS, fault domain, MPS experimental).
  <https://github.com/NVIDIA/k8s-device-plugin>
- NVIDIA MIG User Guide: introduction, supported GPUs, concepts, supported profiles, deployment considerations.
  <https://docs.nvidia.com/datacenter/tesla/mig-user-guide/index.html>
- NVIDIA Multi-Process Service documentation (when to use MPS, limitations, error containment, provisioning, memory
  limit). <https://docs.nvidia.com/deploy/mps/index.html>
- NVIDIA Virtual GPU Software User Guide. <https://docs.nvidia.com/vgpu/latest/grid-vgpu-user-guide/index.html>
- NVIDIA: CUDA on WSL User Guide (limitations). <https://docs.nvidia.com/cuda/wsl-user-guide/index.html>
- Handbook lab: `labs/16-simulated-gpu/run-h5.sh` and `h5_share.py`, runs 1 and 2 on 2026-12-05 (RTX 4070 Laptop GPU,
  driver 621.47, Docker Desktop 29.10.1 with WSL 2, kind v0.33.0, `kindest/node:v1.37.0`).
