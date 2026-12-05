# Lab 16: GPUs in Kubernetes

Part H's Kubernetes labs (H3 to H7). H3 makes a real GPU schedulable on a kind cluster with the handbook's own device
plugin, then uses KWOK fake nodes for fleet-scale scheduling questions. H4 measures Dynamic Resource Allocation (no GPU
needed). H5 shares the real GPU by time-slicing. H6 schedules GPU pods on KWOK nodes: bin-packing, gangs and
topology. H7 shows what simulation can and cannot teach. The authoring machine's GPU is an RTX 4070
Laptop GPU behind Docker Desktop's WSL 2 backend (`DECISIONS.md` D-017). NVIDIA's device plugin and GPU Operator are
not installed here: they need a Linux node with NVIDIA's driver and container toolkit, and are covered from NVIDIA's
documentation in the chapter.

## Prerequisites

- Docker Desktop with GPU support on Windows (WSL 2 backend, an NVIDIA driver): `docker info` must list the CDI device
  `nvidia.com/gpu=all`. The script stops early without it.
- kind v0.33.0 and kubectl; the node image `kindest/node:v1.37.0`.
- Internet access: the kind node pulls `nvidia/cuda:13.5.0-base-ubuntu24.04` and `python:3.14.10-slim` itself (both
  pinned by digest), and the script downloads KWOK v0.8.0's manifests.
- bash and Python 3 on the host (standard library only).

On a Linux host with NVIDIA's container toolkit, the WSL-specific parts (`/dev/dxg`, `/usr/lib/wsl`) do not apply.
Use NVIDIA's device plugin with the toolkit configured for containerd in the kind node instead; this lab does not
cover that setup.

## Part H3: a device plugin on a real GPU, and KWOK GPU nodes (`run-h3.sh`)

**Status: tested.** 29/29 checks on runs 1 and 2 of the final script on 2026-12-05. Two earlier runs: the first
failed three checks because the checker looked for the word "Error" while the API server says "is invalid"; the
second passed 28/28 before the `allocatedResourcesStatus` check was added.

```bash
bash labs/16-simulated-gpu/run-h3.sh          # about 6 minutes on a warm image cache
KEEP=1 bash labs/16-simulated-gpu/run-h3.sh   # keep the kind cluster h3 afterwards
```

Files:

| File | What it is |
|---|---|
| `h3-kind.yaml` | kind cluster: a control plane and one worker labelled `handbook.example/gpu-node=true`, with `/usr/lib/wsl` mounted read-only |
| `deviceplugin/main.go` | The handbook's device plugin (v1beta1 API): registers a resource, streams devices with health, answers `Allocate` with `/dev/dxg`, a mount of `/usr/lib/wsl` and `LD_LIBRARY_PATH`. A file `unhealthy-<id>` in its health directory marks a device unhealthy. Not NVIDIA's plugin. |
| `deviceplugin/Dockerfile` | Static Go build on distroless (Go 1.27.4, grpc v1.85.0, `k8s.io/kubelet` v0.37.0) |
| `h3-plugin.yaml` | The plugin as a DaemonSet in `kube-system` on GPU-labelled nodes |
| `h3-gpu-pod.yaml` | A pod with `limits: {nvidia.com/gpu: 1}`: an init container copies the CUDA 13.5 runtime from NVIDIA's base image; the main container is plain Python and runs `nvidia-smi -L` and `labs/24-gpu/h2_cuda.py` |

What it does:

1. **Before any plugin.** Reads the worker's `nvidia.com/gpu` capacity and allocatable (absent) and applies the GPU
   pod, which stays Pending.
2. **Plugin up.** Builds and loads the plugin image, applies the DaemonSet, times registration to allocatable and to
   the pending pod being bound, then prints the pod's output and the plugin's log.
3. **No overcommit.** One pod holds the GPU, a second waits, and runs once the first is deleted. A pod without a GPU
   request on the same node gets nothing.
4. **Health.** Marks the device unhealthy and reads capacity, allocatable, the running pod's phase and its
   `allocatedResourcesStatus`. A new pod stays Pending until the device recovers.
5. **Plugin removed.** Deletes the DaemonSet and reads the node and the running pod.
6. **Validation.** Five pod specs through `kubectl apply --dry-run=server`: limits only, requests only, unequal,
   equal, fractional.
7. **KWOK.** Installs KWOK v0.8.0 and three fake nodes with 8 GPUs each, a taint `nvidia.com/gpu=present:NoSchedule`
   and the label `nvidia.com/gpu.product=A100-SXM4-40GB`; then a pod without a toleration, three 6-GPU pods, a 4-GPU
   pod (fragmentation), and selectors for a product the fleet has and one it does not.

Results go to `out/h3-<timestamp>/`: `run.log`, `facts.txt` (every measured value), `checks.txt`, the GPU pod's output
and the plugin's logs.

Measured on the authoring machine (runs 1 and 2 of the final script; ranges where they differed):

| Measurement | Result |
|---|---|
| Plugin ready → allocatable 1 | 6.5 to 6.6 s |
| DaemonSet applied → pending GPU pod bound | 8.0 to 8.2 s |
| GPU pod | device ID, `/dev/dxg`, `nvidia-smi -L` lists the RTX 4070, CUDA runtime 13050 on driver 13050, 1 MiB malloc ok; QoS BestEffort |
| Device unhealthy → allocatable 0 | 3.1 to 4.5 s; capacity 1; running pod unaffected, its `allocatedResourcesStatus` Unhealthy |
| Plugin deleted → allocatable 0 | 9.0 to 9.8 s; capacity 1; the running pod's status still Healthy |
| Fragmentation | 2 GPUs free on each of 3 nodes; a 4-GPU pod Pending |

What is real and what is not: the GPU, the driver, the kubelet's device manager, the API server's validation and the
scheduler are real. The plugin is the handbook's, and its health signal is a file, not a hardware check. The KWOK
nodes have no kubelet and no GPUs; only the scheduler sees them.

Cleanup: the script deletes the cluster unless `KEEP=1`; then `kind delete cluster --name h3`.

## Part H4: Dynamic Resource Allocation (`run-h4.sh`)

**Status: tested.** 34/34 checks on runs 1 and 2 of the final script on 2026-12-05, each on a fresh cluster. Earlier
development runs on a reused cluster found three problems in the script itself, all fixed: flow-style YAML could not
hold the CEL expressions, a namespace labelled by a previous run made the admin-access refusal check pass for the
wrong reason, and two checks assumed the example driver would pick `gpu-0`.

```bash
bash labs/16-simulated-gpu/run-h4.sh          # Docker, kind; about 5 minutes
KEEP=1 bash labs/16-simulated-gpu/run-h4.sh   # keep the kind cluster h4 afterwards
```

No GPU is needed. The scheduler-side parts use KWOK nodes and devices of a made-up driver, `gpu.handbook.example`,
published by hand in `h4-devices.yaml` (every name, model and size is invented). The node-side parts use one real kind
worker.

Files:

| File | What it is |
|---|---|
| `h4-devices.yaml` | Two DeviceClasses (one mapped to the extended resource `handbook.example/gpu`) and ResourceSlices for five KWOK nodes and the real worker: small and large devices, NUMA attributes, a partitionable device with shared counters, a device with consumable capacity |
| `h4-example-driver.yaml` | The Kubernetes tutorial's install of `kubernetes-sigs/dra-example-driver` v0.2.0 (image by digest): DeviceClass, RBAC, PriorityClass, kubelet plugin DaemonSet |

What it does:

1. Lists the `resource.k8s.io` kinds and versions and the published devices.
2. A CEL selector on capacity; the generated claim's owner, reservation, node selector and deletion.
3. Two devices on one NUMA node (`matchAttribute`), until none are left.
4. One ResourceClaim shared by two pods.
5. A prioritized list: one large device, else two small.
6. Admin access, refused and then allowed by a namespace label.
7. An extended resource served by DRA, and the `deviceclass.resource.kubernetes.io/` form.
8. A partitionable device: whole against halves.
9. Consumable capacity: 32Gi shares of an 80Gi device.
10. Preemption for a device-plugin-style resource against a DRA device.
11. A CEL selector that reads a missing attribute.
12. A claim on a real node without the driver.
13. Device taints: a `None` dry run, `NoSchedule`, then `NoExecute`.
14. The example driver on the real node: its ResourceSlice, the pod's variables, the CDI spec, prepare and unprepare,
    and the kubelet's DRA metrics.

Measured (runs 1 and 2 of the final script; allocations were identical across runs unless noted):

| Measurement | Result |
|---|---|
| API | `resource.k8s.io/v1` only; DeviceClass, DeviceTaintRule, ResourceClaim, ResourceClaimTemplate, ResourceSlice |
| DRA shortage message | `cannot allocate all claims` for every kind of shortage |
| Preemption | device-plugin-style resource: low-priority pod deleted; DRA device: high-priority pod Pending |
| Extended resource via DRA | 2 devices through a generated claim; not listed in node allocatable |
| CEL missing attribute | `CEL runtime error: no such key: vendor` in the scheduling message |
| No driver on the node | `DRA driver gpu.handbook.example is not registered`; container never created |
| `NoExecute` device taint → pod deleted | 0.2 and 0.6 s |
| Example driver applied → ResourceSlice | 10.0 and 8.0 s; 9 devices |

What is real and what is not: the API server, scheduler, resourceclaim controller, device-taint eviction controller,
the kubelet on the worker and the example driver are real. The devices on KWOK nodes exist only as ResourceSlices; no
kubelet prepares them. The example driver simulates GPUs and injects environment variables, not devices.

Cleanup: the script deletes the cluster unless `KEEP=1`; then `kind delete cluster --name h4`.

## Part H5: sharing one GPU by time-slicing (`run-h5.sh`)

**Status: tested.** 12/12 checks on runs 1 and 2 of the final script on 2026-12-05, each with a fresh cluster (one
earlier run of the same script, with the cluster kept afterwards, also passed 12/12).

```bash
bash labs/16-simulated-gpu/run-h5.sh          # Docker Desktop with GPU support, kind; about 6 minutes
KEEP=1 bash labs/16-simulated-gpu/run-h5.sh   # keep the kind cluster h5 afterwards
```

Files:

| File | What it is |
|---|---|
| `h5_share.py` | Workloads through the CUDA driver API (ctypes, no toolkit): a full-GPU PTX kernel (`spin`), N processes started together (`multi`), memory allocation with a timed first write (`alloc`), and a kernel that writes to address 0 (`fault`) |

What it does:

1. Prints the device as one process sees it.
2. Runs the kernel in 1, then 2, then 4 processes started at the same moment (Docker, `--gpus all`).
3. Allocates 4 GiB alone, then next to a process holding 6 GiB, timing the first write.
4. Faults one process while another runs 40 launches.
5. Starts a kind cluster with the H3 device plugin at `--count=4` and runs four 1-replica pods together (a fifth
   waits), then two 1-replica pods and one 2-replica pod together.

Measured: see the chapter. The time-slicing here is done by Windows' GPU scheduler under WSL 2, and GPU memory can be
oversubscribed there; on a Linux node both the overhead and the out-of-memory behaviour can differ.

Cleanup: the script deletes the cluster unless `KEEP=1`; then `kind delete cluster --name h5`.

## Part H6: bin-packing, gang scheduling and topology (`run-h6.sh`)

**Status: tested.** 15/15 checks on runs 1 and 2 of the final script on 2026-12-05, each on a fresh cluster (an earlier
run of the same script, with the cluster kept, also passed 15/15).

```bash
bash labs/16-simulated-gpu/run-h6.sh          # Docker, kind; about 5 minutes; no GPU needed
KEEP=1 bash labs/16-simulated-gpu/run-h6.sh   # keep the kind cluster h6 afterwards
```

Files:

| File | What it is |
|---|---|
| `h6-kind.yaml` | One control-plane node with the `GenericWorkload` and `TopologyAwareWorkloadScheduling` feature gates and the `scheduling.k8s.io/v1beta1` API group |
| `h6-binpack-scheduler.yaml` | A second kube-scheduler (the cluster's own image) with a `bin-packing` profile: MostAllocated weighted on `nvidia.com/gpu`, spreading scorers off |

The GPU nodes are four KWOK nodes with 8 `nvidia.com/gpu` each, labelled into two racks
(`topology.example.com/rack`). What it does:

1. Sixteen 1-GPU pods with the default scheduler and then with `bin-packing`, each followed by an 8-GPU pod.
2. Two jobs of eight 4-GPU workers, each needing the whole cluster, created interleaved without gangs.
3. The same as two PodGroups with `gang.minCount: 8`; then the first job is deleted.
4. A PodGroup with `minCount: 4` and three pods, then the fourth.
5. Four 4-GPU pods with the default scheduler; a gang of four constrained to one rack; a gang of five constrained to
   one rack; the gang of five without the constraint.

What is real and what is not: the scheduler, the API server and the Workload API are real; the nodes and their GPUs
are KWOK fakes, so nothing runs and no NUMA or network topology exists below the labels.

Cleanup: the script deletes the cluster unless `KEEP=1`; then `kind delete cluster --name h6`.

## Part H7: what a simulated GPU node can and cannot show (`run-h7.sh`)

**Status: tested.** 11/11 checks on runs 1 and 2 of the final script on 2026-12-05, each on a fresh cluster. An
earlier run failed one check that read the node's allocated GPUs after the short test pod had already finished; the
check now reads the plugin's `Allocate` log.

```bash
bash labs/16-simulated-gpu/run-h7.sh          # Docker, kind; about 6 minutes; no GPU needed
KEEP=1 bash labs/16-simulated-gpu/run-h7.sh   # keep the kind cluster h7 afterwards
```

What it does:

1. Runs the H3 device plugin in simulation mode (`--count=8 --device-node=/dev/nvidia0`) on a kind worker with no
   NVIDIA device and no driver libraries, and the H3 test pod asking for 2 GPUs.
2. Creates 128 KWOK nodes with 8 GPUs each and scales a Deployment to 1,000 single-GPU pods; reports free GPUs per
   node and tries an 8-GPU pod.
3. Scales down to 500 pods and tries forty 8-GPU pods.
4. Patches one fake node's allocatable from 8 to 7 and checks that it stays and that an 8-GPU pod no longer fits there.

Cleanup: the script deletes the cluster unless `KEEP=1`; then `kind delete cluster --name h7`.
