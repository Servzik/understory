# Lab 16: GPUs in Kubernetes

Part H's Kubernetes labs (H3 to H7). H3 makes a real GPU schedulable on a kind cluster with the handbook's own device
plugin, then uses KWOK fake nodes for fleet-scale scheduling questions. The authoring machine's GPU is an RTX 4070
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
