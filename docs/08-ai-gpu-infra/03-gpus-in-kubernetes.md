# H3 GPUs in Kubernetes: device plugins and the GPU Operator

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [H2](02-software-stack.md) (how a container gets a GPU),
[C2](../03-kubernetes/02-runtimes.md) (kubelet, CRI and runtimes).

**Progress**

- [ ] I can trace `nvidia.com/gpu: 1` from the pod spec to a device node in the container
- [ ] I can state the rules for extended resources and the API errors that enforce them
- [ ] I can name each GPU Operator pod and what it is for
- [ ] I can explain why a GPU pod is Pending from its scheduling message

## Why this exists

Three questions come up in every GPU platform interview:

- How does `nvidia.com/gpu: 1` become a device in the container?
- What does each GPU Operator pod do?
- Why is this GPU pod Pending?

The first has a precise answer: the kubelet's device manager and a device plugin, speaking a small gRPC API. The
second is a list of components that each solve one H2 problem on every node. The third is read from the scheduler's
message, once you know the handful of shapes it takes.

This chapter builds the first answer instead of describing it. The handbook's own device plugin, about 180 lines of
Go, registers the authoring machine's real GPU with a kind cluster, and a pod that asks for `nvidia.com/gpu: 1` gets
the device, runs `nvidia-smi` and calls CUDA. The same lab then breaks it on purpose (one device, an unhealthy
device, the plugin removed), checks the API's validation rules, and uses KWOK fake nodes for the fleet-shaped
scheduling questions. Lab: `labs/16-simulated-gpu/run-h3.sh`, runs 1 and 2 on 2026-12-05.

NVIDIA's own device plugin and the GPU Operator were not installed. Their behaviour here is from NVIDIA's
documentation and labelled so.

## Mental model

```text
 pod spec          limits: {nvidia.com/gpu: 1}
     │  API server   integer only, limits required, requests default to and must equal limits
     ▼
 scheduler          node.status.allocatable["nvidia.com/gpu"] minus what scheduled pods hold
     │              (plus taints, tolerations, labels, selectors)
     ▼
 kubelet            device manager picks device IDs from the plugin's healthy list
     │  gRPC       Allocate(device IDs)  ─────────►  device plugin (DaemonSet on the node)
     │             ◄─────────  env, mounts, device nodes, annotations or CDI device names
     ▼
 CRI runtime        creates the container with those additions  (H2: hook or CDI does the injecting)
     ▼
 container          /dev/... + driver libraries + whatever the plugin said
```

Two halves: **counting** (API server, scheduler, node status) knows only an integer per node; **injecting**
(kubelet, plugin, runtime) turns chosen device IDs into a working container. The device plugin is the only
GPU-specific code in the path, and Kubernetes itself knows nothing about GPUs.

## How it actually works

### Extended resources (documentation, measured)

A device plugin advertises an *extended resource*, named `vendor-domain/resourcetype`, for example `nvidia.com/gpu`.
The Kubernetes documentation sets the rules: extended resources are integers, cannot be overcommitted, and devices
are not shared between containers. GPUs go in `limits`; a request without a limit is invalid; if both are set they
must be equal; with only a limit, the request defaults to it.

The lab sent five pod specs to the API server as a server-side dry run (measured, runs 1 and 2, identical messages):

| Resources | Result |
|---|---|
| `limits: 1` | accepted, and the stored pod has `requests: 1` added |
| `requests: 1` only | `Limit must be set for non overcommitable resources` |
| `requests: 1, limits: 2` | `must be equal to nvidia.com/gpu limit of 2` |
| `requests: 2, limits: 2` | accepted |
| `limits: 500m` | `must be an integer`, reported for both limits and the defaulted request |

One more measured detail: the pod that asked only for a GPU had QoS class **BestEffort**. The Kubernetes QoS page
confirms why: the class comes from CPU and memory only, a pod may request other resources and still be BestEffort,
and the kubelet prefers to evict BestEffort pods when the node is under resource pressure.

### The device plugin API (documentation)

The kubelet serves a `Registration` service on `/var/lib/kubelet/device-plugins/kubelet.sock`. A plugin:

1. starts its own gRPC server on a socket in the same directory (it must serve before registering);
2. calls `Register` with its socket name, the API version (`v1beta1`) and the resource name;
3. answers `ListAndWatch` with a stream of device lists, each device an ID and `Healthy` or `Unhealthy`; the kubelet
   turns this into the node's `capacity` and `allocatable`;
4. answers `Allocate` when a container that requests the resource is created. The response lists what the runtime
   must add: environment variables, mounts, device nodes, annotations, or fully qualified CDI device names (the last
   needs the `DevicePluginCDIDevices` feature gate, GA in v1.31).

`GetPreferredAllocation` (let the plugin choose which devices, for topology) and `PreStartContainer` (per-start
setup) are optional and announced in `GetDevicePluginOptions`. A restarted kubelet deletes every socket in the
directory, so plugins watch their own socket and register again. The directory is root-owned on the host, which is
why the documentation says the plugin needs a privileged context; the lab's plugin needed only `runAsUser: 0` with
all capabilities dropped and a hostPath mount (measured).

On health the documentation is specific: an unhealthy device lowers allocatable, not capacity, and pods already
holding it keep it. Since v1.36 the `ResourceHealthStatus` gate is beta and on by default, adding
`allocatedResourcesStatus` to each container status so a pod's own status shows the health of its devices. Before
that, the PodResources API on the kubelet was the way to map devices to pods; the documentation also describes it as
the way monitoring agents attach pod, namespace and container labels to device metrics (H18).

### Measured: the handbook's device plugin on a real GPU

The authoring machine reaches its GPU through Docker Desktop's WSL 2 backend (H2): the device node is `/dev/dxg`,
and the driver's user-space libraries are under `/usr/lib/wsl/lib`. A kind worker started with `/usr/lib/wsl`
mounted already has `/dev/dxg`, because kind nodes are privileged containers. The handbook's plugin
(`labs/16-simulated-gpu/deviceplugin/main.go`, not NVIDIA's) advertises one `nvidia.com/gpu` and, in `Allocate`,
returns:

- the device node `/dev/dxg`, read-write;
- a read-only mount of `/usr/lib/wsl`;
- `LD_LIBRARY_PATH=/usr/lib/wsl/lib`, and an environment variable with the allocated device IDs.

That is the same job NVIDIA's plugin and toolkit do on a Linux node, with the injection done by the plugin's response
instead of a runtime hook or CDI spec. The timeline, from runs 1 and 2:

| Step | Measured |
|---|---|
| Before the plugin | node has no `nvidia.com/gpu` at all; the test pod is Pending: `0/2 nodes are available: 1 Insufficient nvidia.com/gpu, 1 node(s) had untolerated taint(s)` (the control plane's taint) |
| DaemonSet applied → plugin logs "registered" and "ListAndWatch: kubelet connected" | the same second |
| Plugin ready → node `allocatable` shows 1 | 6.5 and 6.6 s (inferred: the wait for the kubelet's next node status update) |
| DaemonSet applied → Pending pod bound to the worker | 8.0 and 8.2 s |
| Registration → `Allocate: container gets devices [h3-worker-gpu-0]` | 6 s (binding, then the init container ran first) |

What the pod printed (run 2):

```text
HANDBOOK_GPU_DEVICE_IDS=h3-worker-gpu-0
LD_LIBRARY_PATH=/usr/lib/wsl/lib
crw-rw-rw- 1 root root 10, 258 Dec  4 22:50 /dev/dxg
GPU 0: NVIDIA GeForce RTX 4070 Laptop GPU (UUID: GPU-975635f8-...)
{"library": "libcudart.so.13.5.37", ..., "driver_version": 13050, "runtime_version": 13050, "device_count": 1, "malloc_1mib": "cudaSuccess"}
```

The pod's image is plain `python:3.14.10-slim`. The CUDA runtime came from an init container, and everything that
made it a GPU pod came from `Allocate`. The node's device plugin directory held `kubelet.sock`, the plugin's
`handbook-gpu.sock` and the kubelet's `kubelet_internal_checkpoint`. Read after run 2, that file is JSON: the
registered devices per resource, and for each allocation the pod UID, container name, resource, device IDs and the
plugin's `Allocate` response, stored base64-encoded. By inference, that record is how a restarted kubelet knows which
devices are already in use.

### Measured: one device, health and removal

| Experiment | Measured (runs 1 and 2) |
|---|---|
| Second pod while the only GPU is held | Pending, `Insufficient nvidia.com/gpu`; `kubectl describe node` shows `nvidia.com/gpu 1 1` allocated |
| First pod deleted | second pod Running 3.5 and 4.0 s later, with the same device ID |
| Pod without a GPU request, same node | no device ID, no `/dev/dxg`, no `/usr/lib/wsl`: nothing is injected without a request |
| Device marked unhealthy (a file the plugin watches) | `allocatable` 0 after 4.5 and 3.1 s; `capacity` stays 1; the pod using it keeps Running |
| The running pod's status | `allocatedResourcesStatus`: `{"health":"Unhealthy","resourceID":"h3-worker-gpu-0"}` for `nvidia.com/gpu` |
| New GPU pod while unhealthy | Pending, even after the pod holding the device was deleted |
| Device healthy again | `allocatable` 1 after 4.6 and 5.3 s; the waiting pod runs |
| Plugin DaemonSet deleted | `allocatable` 0 after 9.8 and 9.0 s, `capacity` still 1, the running GPU pod untouched, and its `allocatedResourcesStatus` still `Healthy` |

The health delays are, by inference, the plugin's own 2-second poll plus the kubelet's status update. After the
plugin was removed its socket file was still in the directory, so the kubelet reacted to the closed connection
(inferred), not to the file. The pod's status kept reporting its device Healthy:
the health field carries what the plugin last said, and a missing plugin says nothing. The lab did not wait to see
whether capacity later drops; treat a node whose allocatable is below its capacity as "a device or its
plugin is unhealthy" and look at the plugin's logs.

### NVIDIA's device plugin (documentation)

NVIDIA's `k8s-device-plugin` is the production version of the same idea. From its README:

- **Prerequisites.** NVIDIA drivers and the Container Toolkit on the node, with `nvidia-container-runtime` set as the
  default low-level runtime, or else a `RuntimeClass` named `nvidia` (next section).
- **Device IDs** are GPU UUIDs by default (`DEVICE_ID_STRATEGY=uuid`), or indexes.
- **How the device list reaches the runtime** (`DEVICE_LIST_STRATEGY`): `envvar` (default, the
  `NVIDIA_VISIBLE_DEVICES` variable read by NVIDIA's runtime, H2), `volume-mounts`, `cdi-annotations` or `cdi-cri`
  (the CRI's CDI device field, which the API section above describes).
- **`FAIL_ON_INIT_ERROR`** (default true): fail on a node without GPUs instead of blocking, so a broken GPU node is
  visible. Setting it to false allows deploying the plugin to every node, GPU or not.
- **`MIG_STRATEGY`** `none | single | mixed`, and time-slicing and MPS configuration (H5).
- **GPU Feature Discovery** (GFD), optional in the plugin's chart and on in the Operator, labels nodes with GPU
  properties such as `nvidia.com/gpu.product`, using Node Feature Discovery underneath.

The `envvar` default is why H2's legacy path still matters: the plugin's answer is an environment variable, and only
NVIDIA's runtime turns it into devices. On a node where the runtime is plain runc, the pod starts with a GPU-free
container, the same thing H2 measured with Docker.

### RuntimeClass (documentation)

A `RuntimeClass` maps a name to a *handler*, a runtime configuration on the node; a pod picks one with
`runtimeClassName` (Kubernetes documentation, stable since v1.20). If the class does not exist or the CRI cannot run
the handler, the pod cannot start. For GPUs it matters on one path: NVIDIA's runtime installed on the node but not as
the default. Then GPU pods need `runtimeClassName: nvidia` (the device plugin README gives the object, handler
`nvidia`). A pod that forgets it is, by inference from the `envvar` strategy, charged a GPU and given nothing: the
environment variable reaches a runtime that ignores it.

The GPU Operator has moved away from this. Its `cdi.enabled` option is true by default from v25.10.0; with it, the
Operator no longer configures the `nvidia` runtime class as the default handler and relies on CDI support in
containerd or CRI-O instead.

### The GPU Operator, pod by pod (documentation)

The GPU Operator installs and manages everything a GPU node needs, as Kubernetes workloads. A default install
(v26.7.3, the current patch release in NVIDIA's installation guide) shows these pods:

| Pod (example names) | What it does |
|---|---|
| `gpu-operator-...` | The operator itself; its configuration is the `ClusterPolicy` custom resource, which the guide checks for `ready` |
| `...-node-feature-discovery-master`, `-worker`, `-gc` | Node Feature Discovery: labels nodes with hardware features; a dependency, deployed by default unless NFD already runs |
| `nvidia-driver-daemonset-...` | The NVIDIA driver as a container (`driver.enabled`, default true). On a node with a pre-installed driver, its init container detects it and labels the node so the driver pod is removed |
| `nvidia-container-toolkit-daemonset-...` | Installs and configures the Container Toolkit (H2) for the node's runtime (`toolkit.enabled`) |
| `nvidia-device-plugin-daemonset-...` | The device plugin: registers `nvidia.com/gpu` |
| `gpu-feature-discovery-...` | GFD: GPU labels such as product |
| `nvidia-dcgm-exporter-...` | GPU telemetry for Prometheus (H18) |
| `nvidia-operator-validator-...` | The operator's validator component |
| `nvidia-cuda-validator-...` | Shown as Completed in the guide's example output, so a run-once pod (its exact checks are not described there) |

The installation guide also lists MIG Manager as part of a default install on every GPU worker node, though it is
absent from the example output. Pre-installed driver and toolkit, as on NVIDIA DGX systems, are handled with
`driver.enabled=false` and `toolkit.enabled=false`. The guide's health check is the same one the lab used: all
operator pods Running or Completed, `ClusterPolicy` ready, and a non-null `nvidia.com/gpu` in each GPU node's
allocatable.

### Labels, taints and node choice (documentation, measured)

Two mechanisms keep GPU nodes for GPU work and send work to the right GPUs:

- **Taints.** The Kubernetes documentation suggests tainting special-hardware nodes and, when the hardware is an
  extended resource, tainting with the resource's name and enabling the `ExtendedResourceToleration` admission
  controller, which adds the matching toleration to any pod that requests the resource. Without that controller,
  every GPU pod needs the toleration written in.
- **Labels.** GFD's `nvidia.com/gpu.product` (and NFD's `feature.node.kubernetes.io/...`) let a pod pick a GPU model
  with a `nodeSelector` or affinity, because the count `nvidia.com/gpu` says nothing about which GPU.

The lab measured both on three KWOK fake nodes with 8 GPUs each, the taint `nvidia.com/gpu=present:NoSchedule` and
the label `nvidia.com/gpu.product=A100-SXM4-40GB` (a value format from NVIDIA's README; the nodes are fake). Results
were identical in runs 1 and 2:

| Pod | Result |
|---|---|
| 1 GPU, no toleration | Pending: `4 node(s) had untolerated taint(s)` (three GPU nodes and the control plane) |
| Three pods of 6 GPUs, tolerating | Running, one per node: 6 of 8 used on each |
| 4 GPUs, tolerating | Pending: `3 Insufficient nvidia.com/gpu`, although 6 GPUs are free across the nodes |
| 1 GPU, selector `nvidia.com/gpu.product: TESLA-T4` | Pending: `4 node(s) didn't match Pod's node affinity/selector` |
| 1 GPU, selector `A100-SXM4-40GB` | Running on a GPU node |

The 4-GPU pod is fragmentation: a pod must fit on one node, so free GPUs spread thinly across nodes are useless to a
large pod. H6 covers bin-packing and gang scheduling, which reduce it.

### Reading "why is my GPU pod Pending?"

The scheduler's message counts nodes by reason. Measured messages, and what each means:

| Message fragment | Meaning | Next step |
|---|---|---|
| `Insufficient nvidia.com/gpu` on every GPU node | all GPUs held, or none advertised | `kubectl describe node`: capacity, allocatable, allocated |
| capacity present, allocatable lower | device unhealthy or plugin gone | device plugin pod and its logs; `allocatedResourcesStatus` on running pods |
| no `nvidia.com/gpu` in capacity at all | plugin never registered: not scheduled to the node, crashed, or no driver | plugin DaemonSet's nodeSelector and logs; operator validator pods |
| `untolerated taint(s)` | the pod lacks the GPU taint's toleration | add it, or enable `ExtendedResourceToleration` |
| `didn't match Pod's node affinity/selector` | wrong product label, or labels missing (GFD not running) | `kubectl get nodes -L nvidia.com/gpu.product` |
| `Insufficient` although the cluster total is enough | fragmentation | H6: bin-packing, smaller pods, or preemption |

## Hands-on

```bash
bash labs/16-simulated-gpu/run-h3.sh        # Docker Desktop with GPU support, kind, kubectl; about 6 minutes
KEEP=1 bash labs/16-simulated-gpu/run-h3.sh # keep the cluster h3 for the exercises
```

Exercises:

1. Change `--count=1` to `--count=4` in `h3-plugin.yaml` and run four pods. All four see the same `/dev/dxg`. What
   has Kubernetes promised that the hardware does not deliver? (H5 calls this time-slicing.)
2. Restart the kubelet on the worker (`docker exec h3-worker systemctl restart kubelet`) and watch the plugin's logs
   and the node's allocatable. Why does the plugin exit, and who brings it back?
3. Remove `nvidia.com/gpu` from the gpu-test pod's limits but keep the `nodeSelector` on the GPU node. What does the
   pod get?
4. Add a fourth KWOK node with 4 GPUs and repeat the fragmentation test. Which pods fit now?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| GPU pod Pending, no `nvidia.com/gpu` on any node | Device plugin not running on GPU nodes, or failing at init | Plugin DaemonSet selector and logs; the operator's validator pods |
| Pod Running but no GPU inside | The plugin's answer was an env variable and the runtime is not NVIDIA's (no default runtime, no `runtimeClassName`) | `ls /dev/nvidia*` in the pod; runtime config; RuntimeClass |
| Allocatable below capacity | Unhealthy device, or the plugin lost its connection | Plugin logs; `allocatedResourcesStatus`; DCGM health (H18) |
| GPU pod evicted first under memory pressure | GPU-only requests give QoS BestEffort (measured) | Set CPU and memory requests, ideally equal to limits (Guaranteed) |
| Plugin crash-loops after a node upgrade | kubelet restarted and removed sockets; plugin does not re-register | Plugin must watch its socket; DaemonSet restarts it |
| Non-GPU pods fill GPU nodes | No taint on GPU nodes | Taint with the resource name; `ExtendedResourceToleration` |
| Large pods Pending with free GPUs | Fragmentation across nodes | Bin-pack (H6); node pools per pod size |
| Pods land on the wrong GPU model | Selecting on count only | GFD labels and `nodeSelector` or affinity |
| Driver pod and pre-installed driver fight | Operator deploying a driver where one exists | `driver.enabled=false`, or rely on the detection label |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Device plugin (integer count) | Simple, stable since v1.26, every scheduler understands it | Cannot express GPU model, memory, topology or sharing inside the request; labels do that outside it |
| DRA (H4) | Requests by attributes, sharing and structured parameters | Newer API, needs DRA drivers |
| GPU Operator | Whole node stack managed in-cluster, driver upgrades by DaemonSet | More moving parts at node start; a driver container in the boot path |
| Pre-installed driver and toolkit (node image) | Fewer pods, predictable boot | Node image rebuilds for every driver change |
| Taint plus `ExtendedResourceToleration` | GPU nodes reserved without editing every pod | Admission controller must be enabled (managed clusters vary) |
| CDI (`cdi.enabled`, default) | No `nvidia` default runtime or RuntimeClass needed | Needs CDI support in containerd or CRI-O |

## Production and senior notes

- **Allocatable below capacity is an alert.** It means a device the kubelet knows about cannot be scheduled. Alert on
  it per node, alongside DCGM health (H18).
- **Give GPU pods CPU and memory requests.** A GPU-only pod is BestEffort (measured) and is evicted first, taking an
  expensive device with it.
- **Plugin failures should be loud.** NVIDIA's default `FAIL_ON_INIT_ERROR=true` exists so a GPU node without a
  working driver shows up as a crash-looping pod, not a node that quietly advertises nothing.
- **Count, then label.** `nvidia.com/gpu` is fungible to the scheduler; anything that is not (model, memory, MIG
  profile) must be expressed with labels, separate resource names or DRA.
- **Validate the node, not just the pods.** The operator's validators, or a canary pod that runs `nvidia-smi` and a
  CUDA call as the lab did, catch driver and toolkit breakage before users do.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Kubernetes knows what a GPU is." | It counts an integer named by a plugin. The lab's plugin advertised a WSL device as `nvidia.com/gpu`, and the scheduler could not tell. |
| "Requests and limits work like CPU." | Integer only, limits required, requests equal to limits; fractions are rejected (measured messages). |
| "An unhealthy GPU is removed from the node." | Capacity stays; allocatable drops; pods already on it keep running (measured). |
| "Deleting the device plugin stops GPU pods." | Running pods were untouched; only new allocations stopped (measured). |
| "A GPU pod is a high-priority pod." | With only a GPU request it is BestEffort (measured). |
| "The device plugin injects the driver." | It returns what to inject; the runtime, NVIDIA's hook or CDI does the injecting, from the host's driver. |

## Interview section

### Say it out loud (about 60 seconds)

> Kubernetes doesn't understand GPUs; it counts an extended resource. A device plugin on each GPU node registers
> `nvidia.com/gpu` with the kubelet over a Unix socket and streams the device list with health; the kubelet publishes
> that as capacity and allocatable. The scheduler only subtracts integers. When a pod that asks for a GPU lands, the
> kubelet picks device IDs and calls the plugin's Allocate, which returns what the container needs: device nodes,
> mounts, environment, or CDI names, and the runtime applies them. I built a 180-line plugin that did this for a real
> GPU on kind: the pending pod was scheduled about 8 seconds after I deployed the plugin, and nvidia-smi and CUDA worked
> in a plain Python image. The GPU Operator packages the whole node stack: driver container, container toolkit,
> device plugin, feature discovery labels, DCGM exporter and validators. Pending GPU pods are almost always one of:
> no allocatable GPUs, an untolerated taint, a selector on a label nobody has, or fragmentation.

### Fundamental

**Q1. What are the rules for requesting a GPU in a pod spec?** Integers only, set in limits; requests default to
limits and must equal them if given. The API server rejects the rest; the lab's messages were "Limit must be set for
non overcommitable resources" and "must be an integer".

**Q2. What does a device plugin send the kubelet, and when?** At start, `Register` with its socket, API version and
resource name. Then a `ListAndWatch` stream of device IDs with health, resent on every change. On each container
start that requests the resource, the `Allocate` response with what to inject.

### Senior

**Q3. A node shows `nvidia.com/gpu` capacity 8 and allocatable 7. What happened and what do you do?** One device is
reported unhealthy, or the plugin has lost its connection (then all would drop). Pods already on that device keep
it. Check the plugin's logs and `allocatedResourcesStatus` on pods there, then DCGM and XID errors (H10, H18). Drain
or cordon if the GPU needs replacing, after checkpoint-aware handling of long jobs.

**Q4. GPU pods are Running but frameworks report no CUDA devices. Where do you look?** The injection half: does the
container have `/dev/nvidia*`? If not, the plugin's env-var answer reached a runtime that ignores it: the node's
default runtime is not NVIDIA's and the pod has no `runtimeClassName`, or CDI is not enabled in containerd. Then H2's
version checks.

### Staff

**Q5. Design the GPU node layer for a multi-tenant cluster with three GPU models.** One node pool per model, each
tainted with the resource name and labelled by GFD. `ExtendedResourceToleration` where the platform allows it, else
injected tolerations by policy. GPU Operator with driver pinned per pool and upgraded in waves, CDI mode, validators
gating node readiness. Alerts on allocatable below capacity and on plugin restarts. Admission policy that requires CPU
and memory requests on GPU pods. Kueue (H11) for quota by team and model, and DRA (H4) where requests need attributes
the integer cannot express.

## One-screen cheat sheet

| | |
|---|---|
| Chain | pod limits → API validation → scheduler (allocatable) → kubelet device manager → plugin `Allocate` → CRI → container |
| Rules | integer; limits; requests = limits; no overcommit; no sharing between containers |
| Plugin API | `Register` on `kubelet.sock`; `ListAndWatch` (IDs + health); `Allocate` (env, mounts, devices, annotations, CDI names); optional `GetPreferredAllocation`, `PreStartContainer` |
| Health | unhealthy → allocatable down, capacity same, pod keeps device; `allocatedResourcesStatus` (beta, v1.36) |
| Measured | plugin ready → allocatable 6.5 s; Pending pod bound about 8 s after the DaemonSet; plugin removed → allocatable 0 in 9 to 10 s |
| NVIDIA plugin | `DEVICE_LIST_STRATEGY` envvar (default) / volume-mounts / cdi-annotations / cdi-cri; UUID IDs; `FAIL_ON_INIT_ERROR=true` |
| RuntimeClass | `runtimeClassName: nvidia` when NVIDIA's runtime is not the default; Operator in CDI mode (default from 25.10) avoids it |
| Operator pods | operator, NFD, driver, toolkit, device plugin, GFD, DCGM exporter, validators, MIG Manager |
| Pending | Insufficient · untolerated taint · selector mismatch · fragmentation |

## Self-check

1. Why was the lab's GPU pod BestEffort, and why does it matter?
2. A device turns unhealthy while a training pod uses it. What happens to the pod and to new pods?
3. Why could a 4-GPU pod not run with 6 GPUs free?

<details markdown="1"><summary>Answers</summary>

1. QoS classes come from CPU and memory requests and limits only. With none set, the pod is BestEffort and is among
   the first evicted under node memory pressure.
2. The pod keeps the device and keeps running until its code fails (measured: still Running). New pods are not given
   it: allocatable dropped to 0 and a new pod stayed Pending even after the device was free.
3. A pod must fit on one node. The free GPUs were 2 on each of three nodes.

</details>

## Sources

- Kubernetes: Device Plugins (registration, API, Allocate response, kubelet restarts, unhealthy devices,
  `ResourceHealthStatus`, PodResources API).
  <https://kubernetes.io/docs/concepts/extend-kubernetes/compute-storage-net/device-plugins/>
- Kubernetes: Schedule GPUs (limits only, requests default to limits, labels).
  <https://kubernetes.io/docs/tasks/manage-gpus/scheduling-gpus/>
- Kubernetes: Pod Quality of Service Classes (BestEffort criteria and eviction order).
  <https://kubernetes.io/docs/concepts/workloads/pods/pod-qos/>
- Kubernetes: Runtime Class. <https://kubernetes.io/docs/concepts/containers/runtime-class/>
- Kubernetes: Taints and Tolerations (special hardware, `ExtendedResourceToleration`).
  <https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/>
- NVIDIA k8s-device-plugin README (prerequisites, RuntimeClass, `DEVICE_LIST_STRATEGY`, `DEVICE_ID_STRATEGY`,
  `FAIL_ON_INIT_ERROR`, `MIG_STRATEGY`, GFD). <https://github.com/NVIDIA/k8s-device-plugin>
- NVIDIA GPU Operator: About the Operator (components).
  <https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/overview.html>
- NVIDIA GPU Operator: Installing the NVIDIA GPU Operator (v26.7.3, default pods, NFD, `cdi.enabled`,
  `driver.enabled`, `toolkit.enabled`, verification).
  <https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/getting-started.html>
- Kubernetes Device Plugin API v1beta1 Go package. <https://pkg.go.dev/k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1>
- KWOK releases (v0.8.0). <https://github.com/kubernetes-sigs/kwok/releases>
- Handbook lab: `labs/16-simulated-gpu/run-h3.sh` and `deviceplugin/main.go`, runs 1 and 2 on 2026-12-05 (kind
  v0.33.0, `kindest/node:v1.37.0`, Docker Desktop 29.10.1 with WSL 2, driver 621.47, KWOK v0.8.0).
