# H7 Simulated GPU nodes

**Reading time:** 20 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [H3](03-gpus-in-kubernetes.md) to [H6](06-scheduling-gpus.md), and [C25](../03-kubernetes/25-scale-limits.md)
for KWOK at scale.

**Progress**

- [ ] I can build fake GPU nodes with KWOK and a mock device plugin
- [ ] I can say, for each GPU lab in this part, what was real and what was fake
- [ ] I can name what simulation cannot teach and where to learn it instead

## Why this exists

GPUs are scarce and expensive, so most of the work on a GPU platform happens without them: scheduler configuration,
quotas, admission policies, controllers, dashboards. Simulation makes that work cheap and fast, and also makes it easy
to fool yourself. The one question the plan asks of this chapter is the one to ask of every simulated result:

- What is real and what is fake in this lab?

This chapter builds both kinds of fake GPU node used in H3 to H6, shows exactly where each stops being true, and
collects the answer for every lab in Part H. Lab: `labs/16-simulated-gpu/run-h7.sh`, runs 1 and 2 on 2026-12-05.

## Mental model

```text
                       API object   scheduler   kubelet   device plugin   container   GPU   driver
 KWOK node                 real        real       fake        none          none      none   none
 kind node + mock plugin   real        real       real        real*         real      none   none
 kind node + real plugin   real        real       real        real          real      real   real (H3, via WSL)

 * real gRPC, real Allocate; the devices it reports do not exist
```

Everything above the kubelet can be simulated well, because it only reads and writes API objects. Everything below
it, the device and what runs on it, cannot.

## How it actually works

### Fake nodes with KWOK (documentation, measured)

KWOK ("Kubernetes WithOut Kubelet") simulates the lifecycle of nodes and pods: a controller watches Node and Pod
objects and writes the status a kubelet would, driven by configurable *stages*. Its documentation contrasts it with
kubemark, a kubelet that does not run containers and needs memory per node, and with kind, a real cluster. It says
KWOK can reliably maintain 1,000 nodes and 100,000 pods. A GPU node is just a Node object whose status lists
`nvidia.com/gpu`, as in every lab here:

```yaml
status:
  allocatable: {cpu: "96", memory: 1Ti, pods: "110", nvidia.com/gpu: "8"}
  capacity: {cpu: "96", memory: 1Ti, pods: "110", nvidia.com/gpu: "8"}
```

Measured on a kind cluster with KWOK v0.8.0 (runs 1 and 2):

| Step | Result |
|---|---|
| 128 fake nodes of 8 GPUs applied | all Ready within 1 s; the fleet advertised 1,024 GPUs |
| A Deployment scaled to 1,000 single-GPU pods | all Running after 50 s in both runs (the controller manager's default client rate, C25) |
| Free GPUs left | 24, one each on 24 nodes; no node with 8 free; an 8-GPU pod Pending |
| Scaled down to 500 pods | 524 free GPUs; 0 and 3 nodes wholly free; 0 and 3 of 40 eight-GPU pods ran |
| One node's allocatable patched from 8 to 7, as a device plugin reporting a bad GPU would | stayed 7 after 30 s (KWOK did not reset it); an 8-GPU pod pinned there was Pending: `Insufficient nvidia.com/gpu` |

The scale-down row is H6's fragmentation at fleet size. Half the fleet's GPUs were free, enough for 65 eight-GPU
jobs, yet at most 3 could run. The ReplicaSet documentation explains why: on scale-down, pods on nodes with more
replicas are deleted first, which evens the remaining pods out across nodes and leaves almost every node partly used. This is the kind of result
simulation is good for: a scheduling or controller behaviour that only shows at scale, found in minutes on a laptop.

### Fake devices with a mock device plugin (measured)

The handbook's device plugin (H3) has a simulation mode: when its device node does not exist on the node, it still
registers and advertises `--count` devices but injects nothing. On a kind worker with no NVIDIA device node and no
driver libraries, started with `--count=8 --device-node=/dev/nvidia0`:

- the plugin logged `real device: false`, and the node advertised 8 `nvidia.com/gpu`;
- a pod asking for 2 was scheduled, and the kubelet called `Allocate` for two device IDs, which the pod received in
  its environment;
- inside the pod there was no device node and no `nvidia-smi`, and the CUDA runtime reported driver version 0 and
  `cudaErrorInsufficientDriver` for the device count and for a 1 MiB allocation. The pod still exited successfully,
  because the script only printed the errors.

The whole Kubernetes side, from the scheduler to the kubelet's device manager to the plugin's gRPC calls, behaved
exactly as on a GPU node. Only the workload could tell. That is the point of a mock plugin: test everything
Kubernetes does with the resource. It is also the trap: a green pod proves nothing about the GPU.

### Real or fake, lab by lab

| Lab | Real | Fake or absent |
|---|---|---|
| H1, H2 (`labs/24-gpu`) | GPU, driver, CUDA, container toolkit (WSL 2) | Data-centre features: NVLink, MIG, multi-GPU, Linux driver stack |
| H3 device plugin | GPU, driver, kubelet device manager, scheduler, API validation | NVIDIA's plugin and GPU Operator (the plugin is the handbook's); health signal is a file |
| H3 KWOK part | Scheduler, taints, selectors | Nodes, GPUs |
| H4 DRA | API server, scheduler's DRA allocation, controllers, example driver on a real kubelet | Devices on KWOK nodes (hand-published slices); example driver's GPUs are simulated |
| H5 sharing | GPU, driver, time-slicing, kubelet, plugin replicas | MIG, MPS, vGPU (documentation); Linux memory behaviour (WSL pages memory) |
| H6 scheduling | Scheduler, Workload API, second scheduler | Nodes, GPUs, racks and their network |
| H7 | API objects, scheduler, controller manager, kubelet and plugin gRPC | Every device |

### What simulation cannot teach

- **Performance.** Throughput, memory bandwidth, the roofline, batching gains (H1, H15) need a GPU. So does the cost
  of sharing (H5 measured about 20% lost to time-slicing).
- **Drivers and runtimes.** Version mismatches, injection paths, CDI specs (H2) need the real stack.
- **Hardware failure.** XID errors, ECC faults, thermal throttling, a GPU falling off the bus (H10). A file that
  marks a device unhealthy tests your reaction, not your detection.
- **Collective communication.** NCCL, NVLink and InfiniBand behaviour and stragglers (H9) need several real GPUs and
  a real network.
- **Node-side scheduling.** NUMA alignment by the Topology Manager (H6) needs real topology.
- **Capacity reality.** Fake nodes never fail to provision; cloud GPU capacity often does (H8).

Where to learn them instead: one real GPU for the software stack and single-GPU behaviour (as this handbook does),
small cloud instances for multi-GPU and MIG (H8), and vendor documentation for what neither can show.

## Hands-on

```bash
bash labs/16-simulated-gpu/run-h7.sh          # Docker, kind; about 6 minutes; no GPU needed
KEEP=1 bash labs/16-simulated-gpu/run-h7.sh   # keep the cluster h7
```

Exercises:

1. With `KEEP=1`, run the scale-down again with the H6 bin-packing scheduler for the Deployment. How many nodes are
   wholly free at 500 pods?
2. Write a KWOK Stage that moves pods labelled `fail=true` to `Failed` after 30 seconds, and use it to test a Job's
   `backoffLimit`.
3. Patch a fake node's allocatable to 0 and watch what a GPU-utilisation dashboard built on allocatable would show.

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Tests pass on fake nodes, jobs fail on real ones | The workload, driver or device was never exercised | Keep a real-GPU smoke test in the pipeline |
| Fake node status reverts | A simulator stage or controller rewrites it | Check the KWOK stages in use; patch status, not spec |
| Simulated scale results look too good | Fake nodes have no kubelet load, image pulls or network | Treat control-plane numbers as an upper bound (C25) |
| Mock plugin used in a real cluster | Pods get GPU resources and no GPU | Label and taint mock nodes; never mix with real pools |

## Trade-offs and alternatives

| Tool | Real | Cost | Good for |
|---|---|---|---|
| KWOK | API, scheduler, controllers | Minimal memory per node | Scheduling, quotas, controllers at scale |
| kubemark | Also a real kubelet (no containers) | Memory per node | Kubelet and API load testing |
| kind + mock plugin | Kubelet, device manager, plugin gRPC | One container per node | Device plugin and admission logic |
| kind + real GPU | The device path end to end | A GPU | Driver, injection, single-GPU behaviour |
| Cloud GPU instances | Everything | Money, quota (H8) | Multi-GPU, MIG, NCCL, failures |

## Production and senior notes

- **Simulate the control plane, test the data plane for real.** Scheduler policies, Kueue quotas and controllers
  belong in a KWOK test cluster; driver upgrades and images belong on a real GPU canary.
- **Make fakes obvious.** Label fake nodes and mock plugins clearly; the lab's mock pod looked perfectly healthy.
- **Consolidate after scale-downs.** Set `controller.kubernetes.io/pod-deletion-cost`, or move pods off
  partly used GPU nodes, so whole nodes come free for large jobs and for the autoscaler.
- **Keep a real smoke test.** One pod that runs `nvidia-smi` and a CUDA call on every new node image catches what
  simulation cannot.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "If the pod got `nvidia.com/gpu`, it has a GPU." | The mock pod got two device IDs and no GPU (measured). |
| "KWOK simulates GPUs." | It simulates node and pod status; a GPU is a number someone wrote into the Node object. |
| "Fragmentation is a small-cluster problem." | At 1,024 fake GPUs, 524 free GPUs fitted at most 3 eight-GPU pods after a scale-down (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> For GPU platform work I simulate the control plane and test the device path for real. KWOK fakes nodes by writing
> their status, so a GPU node is a Node object with nvidia.com/gpu in it, and 128 of them came up in seconds on a
> laptop. That is enough to test the scheduler, quotas and controllers at scale. I found that after scaling 1,000
> single-GPU pods down to 500, half the GPUs were free and at most three 8-GPU jobs fitted. A mock device plugin goes one layer
> further: a real kubelet calls its Allocate, but the devices don't exist. My pod got two GPU IDs and CUDA said there
> was no driver. So simulation can't tell me about performance, drivers, XIDs, NCCL or NUMA. For those I use a real
> GPU, and cloud instances for multi-GPU.

### Fundamental

**Q1. How do you make a fake GPU node?** With KWOK, create a Node whose status lists `nvidia.com/gpu` in capacity and
allocatable; KWOK keeps it Ready and runs pods on it in status only. Or run a mock device plugin on a real kind node.

### Senior

**Q2. What can a mock device plugin test that KWOK cannot?** The kubelet's device manager and the plugin's gRPC
lifecycle: registration, ListAndWatch, health, Allocate and what it returns, kubelet restarts. KWOK has no kubelet.

### Staff

**Q3. How would you test a GPU scheduling change before rolling it out to a 2,000-GPU fleet?** Replay the fleet's
node shapes and a recorded workload mix on a KWOK cluster with the new scheduler configuration. Compare
fragmentation, queue times and gang waits with the current configuration. Then canary on one real pool with alerts
on pending GPU pods.

## One-screen cheat sheet

| | |
|---|---|
| KWOK | Node status with `nvidia.com/gpu`; no kubelet; 1,000 nodes / 100,000 pods per its docs |
| Mock plugin | real kubelet and gRPC, devices that don't exist; pod gets IDs, CUDA says no driver (measured) |
| Simulation shows | scheduling, quotas, controllers, fragmentation at scale, reactions to allocatable changes |
| Simulation hides | performance, drivers, XIDs, NCCL, NUMA, capacity |
| Rule | simulate the control plane, test the data plane on a real GPU |

## Self-check

1. Why did the mock pod "succeed"?
2. Why could no 8-GPU pod run with half the fake fleet free?

<details markdown="1"><summary>Answers</summary>

1. Kubernetes did everything it does for a GPU pod, and the script only printed CUDA's errors. Nothing checked that a
   GPU existed.
2. Scale-down deletes pods from nodes with more replicas first, so the remaining pods stayed spread over almost every
   node and at most 3 nodes had all 8 GPUs free.

</details>

## Sources

- KWOK documentation: overview (comparison with kubemark and kind, scale) and Stages configuration.
  <https://kwok.sigs.k8s.io/>, <https://kwok.sigs.k8s.io/docs/user/stages-configuration/>
- kubernetes-sigs/kwok (v0.8.0). <https://github.com/kubernetes-sigs/kwok>
- Kubernetes: ReplicaSet (scaling down: pods on nodes with more replicas first; pod deletion cost).
  <https://kubernetes.io/docs/concepts/workloads/controllers/replicaset/>
- Kubernetes: Device Plugins. <https://kubernetes.io/docs/concepts/extend-kubernetes/compute-storage-net/device-plugins/>
- Handbook lab: `labs/16-simulated-gpu/run-h7.sh`, runs 1 and 2 on 2026-12-05 (kind v0.33.0, `kindest/node:v1.37.0`,
  KWOK v0.8.0).
