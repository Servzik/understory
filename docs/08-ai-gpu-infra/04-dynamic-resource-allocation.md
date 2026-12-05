# H4 Dynamic Resource Allocation

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [H3](03-gpus-in-kubernetes.md) (device plugins and extended resources).

**Progress**

- [ ] I can name the four DRA kinds and say who creates each
- [ ] I can say what DRA expresses that `nvidia.com/gpu: 1` cannot, with an example of each
- [ ] I can state which DRA features are stable, beta or alpha in v1.37
- [ ] I can plan a migration from a device plugin to a DRA driver

## Why this exists

H3 ended on a limit: to the scheduler a GPU is an integer. It cannot ask for "a GPU with 80 GiB", "two GPUs on the same
NUMA node", "a large GPU, or else two small ones", "half of one GPU", or "the same GPU for these two pods". Labels and
extra resource names work around some of this; Dynamic Resource Allocation (DRA) replaces the integer with a claim
the scheduler can reason about.

Interviewers ask three things:

- What can DRA express that an integer count cannot?
- How mature is it?
- How do you migrate?

This chapter answers all three by measuring them. The lab publishes the devices of a made-up driver as ResourceSlices
on KWOK fake nodes, so the scheduler's allocation is real while nothing runs on a node, and then installs the
Kubernetes project's example DRA driver on a real kind node to show the node side. Lab:
`labs/16-simulated-gpu/run-h4.sh`, runs 1 and 2 on 2026-12-05, 34/34 checks each. Kubernetes v1.37 throughout.

## Mental model

```text
 driver (DaemonSet)        ──publishes──►  ResourceSlice     devices + attributes + capacity, per node pool
 admin or driver           ──creates────►  DeviceClass       "which devices count as a GPU" (CEL), optional extended resource name
 workload operator         ──creates────►  ResourceClaim     "what I need": class, CEL selectors, count, constraints
                                           or ResourceClaimTemplate (one claim per pod)
 pod spec                  ──references─►  the claim by name
     │
 scheduler                 picks devices for the claim AND a node that can reach them; writes the allocation
     │                     into the claim's status (first fit, pools and slices in name order)
 kubelet                   ──NodePrepareResources──►  driver's kubelet plugin  ──►  CDI spec  ──►  runtime
                           ──NodeUnprepareResources─► on pod deletion
```

The shift from H3: the request is an object (like a PersistentVolumeClaim), the devices are published with
attributes the scheduler can read, and the scheduler, not the kubelet, picks the devices.

## How it actually works

### Maturity in v1.37 (documentation, measured)

DRA is stable since Kubernetes v1.35 (first available in v1.30) and served as `resource.k8s.io/v1`. The lab's API
server listed exactly one version, `resource.k8s.io/v1`, and five kinds: DeviceClass, ResourceClaim,
ResourceClaimTemplate, ResourceSlice and DeviceTaintRule (measured). Drivers built for `v1beta1` or `v1beta2` need
those API groups enabled by hand.

The core is stable; many features around it are not. From the Kubernetes documentation for v1.37:

| Feature | State in v1.37 | Measured here |
|---|---|---|
| Core: classes, claims, templates, slices, CEL selectors | Stable (v1.35) | yes |
| Prioritized list (`firstAvailable`) | Stable (v1.36) | yes |
| Admin access | Stable (v1.36) | yes |
| Extended resource allocation by DRA | Stable (v1.37) | yes |
| Device taints and DeviceTaintRule | Stable (v1.37) | yes |
| ResourceClaim device status (driver-written `status.devices`) | Stable (v1.37) | no |
| Partitionable devices (shared counters) | Beta, on (v1.36) | yes |
| Consumable capacity (`allowMultipleAllocations`) | Beta, on (v1.36) | yes |
| Device binding conditions | Beta (v1.36); needs two feature gates | no |
| Device health in pod status (`ResourceHealthStatus`) | Beta, on (v1.36); driver must implement it | no |
| Workload (PodGroup) ResourceClaims | Beta, off (v1.37) | no |
| Node allocatable resources, list-type and derived attributes, compatibility groups, optional node operations | Alpha, off | no |

The documented limitation that matters most: **the scheduler does not preempt for DRA resources**. A high-priority
pod waits until the device is freed.

### The four kinds (documentation)

- **ResourceSlice**: published by the driver. One or more devices in a *pool*, each with attributes (typed: string,
  int, bool, version) and capacities, and which nodes can reach them (one node, a node selector, or all nodes). A
  driver's controller reconciles its slices and overwrites manual edits; the lab had no driver for its slices, so
  nothing did.
- **DeviceClass**: a named CEL filter, created by an admin or the driver: "devices of driver X", "the small ones".
- **ResourceClaim**: a request: one or more named requests, each naming a class, with CEL selectors, a count or
  `allocationMode: All`, optional capacity, plus constraints across requests. Shared by every pod that names it, and
  managed by you.
- **ResourceClaimTemplate**: a claim stamped out per pod by the resourceclaim controller, owned by and deleted with
  that pod.

Kubernetes also defines standard attribute names under `resource.kubernetes.io`: `numaNode`, `pciBusID` and
`pcieRoot`, so constraints can align devices from different drivers.

### Measured: what an integer cannot say

Devices published on KWOK nodes (all invented: names, models and sizes describe no product): `dra-0` four "small"
40Gi devices, two per NUMA node; `dra-1` two "large" 80Gi devices; `dra-2` one partitionable device; `dra-3` one
shareable device with 80Gi; `dra-4` one device. Runs 1 and 2 gave identical allocations.

| Request | Result |
|---|---|
| CEL: model small or large **and** `memory.compareTo(quantity("80Gi")) >= 0` | a large device on `dra-1`. The generated claim was owned by the pod, reserved for it, carried a node selector for `dra-1`, and was deleted with the pod |
| `count: 2`, constraint `matchAttribute: resource.kubernetes.io/numaNode` | first pod: gpu-0 and gpu-1 (NUMA 0); second: gpu-2 and gpu-3 (NUMA 1); third: Pending |
| One ResourceClaim, two pods | both pods on `dra-1`, one device, `reservedFor` lists both. The claim had no allocation until the first pod used it |
| `firstAvailable`: one large, else two small | first pod: `gpu/large`; the next two: `gpu/two-small` (two devices each); the fourth: Pending |
| `adminAccess: true`, `allocationMode: All`, large | refused in an unlabelled namespace; in a namespace labelled `resource.kubernetes.io/admin-access=true`, both large devices were allocated **while both were in use** by other claims |

The refusal text, measured: `admin access to devices requires the resource.kubernetes.io/admin-access: true label on
the containing namespace` (a `Forbidden` on `spec.devices.requests[0].adminAccess`).

The scheduler's message for every DRA shortage was the same: `6 cannot allocate all claims` (six KWOK nodes),
next to the usual taint and selector counts. It says that the claim does not fit, not why; the claim's selectors and
the slices are where to look.

### Measured: sharing one GPU, two ways

**Partitionable devices** model MIG-like layouts (H5). The lab's `dra-2` publishes a counter set of 80Gi in one slice
and three devices drawing on it in another: `gpu-0-whole` (80Gi) and two halves (40Gi each). Measured: with the whole
device allocated, a half was Pending; after it was freed, both halves were allocated, and then a request for the whole
was Pending. The scheduler did the arithmetic; the claim only named a profile.

**Consumable capacity** lets several claims take shares of one device marked `allowMultipleAllocations`. Requests of
`capacity: {requests: {memory: 32Gi}}` against the 80Gi device: two allocated, each with `consumedCapacity` 32Gi and its
own `shareID`; the third was Pending, because 96Gi exceeds 80Gi. This is accounting, not isolation: whether two
shares are kept apart on the hardware is the driver's business (H5).

### Measured: migration through extended resources

The migration path is stable in v1.37. A DeviceClass may carry `extendedResourceName`, and the scheduler then
satisfies ordinary extended-resource requests from DRA devices. The lab's class `gpu-small` maps
`handbook.example/gpu` to the small devices:

- A pod with only `limits: {handbook.example/gpu: 2}` ran on `dra-0` with two small devices. Kubernetes generated a
  claim (`ext-2-extended-resources-...`) with one request for 2 devices of class `gpu-small`, and recorded it in the
  pod's `status.extendedResourceClaimStatus` with a mapping from container to request.
- The node's allocatable did **not** list `handbook.example/gpu`: capacity comes from ResourceSlices, not node status.
- The built-in form `deviceclass.resource.kubernetes.io/<class>: 1` worked for a class without a mapping: one device
  from `gpu.handbook.example`, on a different node in each run (`dra-1`, then `dra-4`).

Per the documentation, one extended resource may be served by a device plugin on some nodes and by DRA on others, but
on a given node by one or the other. So a fleet can move node pool by node pool while pod specs keep
`nvidia.com/gpu: 1`.

### Measured: no preemption

Two KWOK nodes, two single-device setups, a low (100) and a high (100000) PriorityClass:

| Resource | High-priority pod | Low-priority pod |
|---|---|---|
| `nvidia.com/gpu: 1` (device plugin style, node status) | Running on `dp-0` | deleted (preempted) |
| DRA claim for the one `solo` device | Pending: `Preemption is not helpful for scheduling` | still Running after 20 s |

This is the documented limitation, and it shapes design: with DRA, priority alone will not free a GPU. Quota and
admission (Kueue, H11) have to do it.

### Measured: device taints, the DRA way to drain one GPU

A DeviceTaintRule taints devices chosen by class, driver, pool or device name, without touching the driver:

1. `effect: None` is a dry run. Status, measured: `1 published device selected. 1 allocated device selected. 1 pod
   would be evicted in 1 namespace if the effect was NoExecute.`
2. `NoSchedule`: the pod using the device kept running; a new claim got the other large device; a third waited.
3. `NoExecute`: the pod using the device was deleted 0.2 and 0.6 s after the rule changed, with the event
   `DeviceTaintManagerEviction` from the device-taint-eviction-controller in kube-controller-manager.

Claims can tolerate device taints, including with a delay, the same way pods tolerate node taints. Admin access is not
exempt: an admin claim must tolerate them too.

### Measured: a CEL error is a scheduling error

A selector reading an attribute that one published device lacks, `device.attributes[...].vendor == "acme"`, left the
pod Pending with the scheduler's message, in part: `CEL runtime error: no such key: vendor. consider using CEL
optional chaining`. One device without the attribute stopped the pod from scheduling anywhere. Guard
optional attributes with `has()` or `.?`.

### The node side (documentation, measured)

The kubelet talks to a driver's **kubelet plugin**, which registers through `/var/lib/kubelet/plugins_registry` and
serves on a socket under `/var/lib/kubelet/plugins`. When a pod with a claim starts, the kubelet calls
`NodePrepareResources`; the driver prepares the device and returns CDI device names (H2), which the runtime applies.
On pod deletion it calls `NodeUnprepareResources`.

Two measurements on a real kind worker:

- **No driver.** A slice published by hand for the worker let the scheduler allocate and bind, but the container
  never started: `ContainerCreating`, with the kubelet event `FailedPrepareDynamicResources ... DRA driver
  gpu.handbook.example is not registered`. Allocation is a control-plane act; preparation needs the driver on the node.
- **The example driver** (`registry.k8s.io/dra-example-driver` v0.2.0, installed from the Kubernetes tutorial's
  manifests): its ResourceSlice for the worker appeared 10.0 and 8.0 s after applying it, with 9 simulated devices
  (attributes `index`, `model`, `uuid`, `driverVersion`, capacity `memory: 80Gi`). The registry directory held
  `gpu.example.com-reg.sock`. A pod with a claim got `GPU_DEVICE_<n>=gpu-<n>` plus `..._RESOURCE_CLAIM`,
  `..._SHARING_STRATEGY=TimeSlicing` and `..._TIMESLICE_INTERVAL=Default`. The same variables were in a CDI spec the
  driver wrote at `/var/run/cdi/k8s.gpu.example.com-gpu_<claim-uid>.yaml` (kind `k8s.gpu.example.com/gpu`), next to
  a `..._common.yaml`. The driver logged `PrepareResourceClaims is called`; on deletion `UnprepareResourceClaims is
  called`, the per-claim CDI file was removed, and the claim went back to `pending`.

The kubelet's metric `dra_operations_duration_seconds` was present with `operation_name` `PrepareResources` and
`UnprepareResources` and an `is_error` label; the one `is_error="true"` PrepareResources count came from the
no-driver pod (measured; counts not investigated further).

### NVIDIA's DRA driver (documentation)

NVIDIA's driver now lives at `kubernetes-sigs/dra-driver-nvidia-gpu` and needs Kubernetes 1.32 or newer. Its README
describes two parts. **ComputeDomains**, for multi-node NVLink (it manages IMEX underneath), are officially supported.
**GPU allocation**, including dynamic MIG, can be tried but is not yet officially supported. In practice that keeps
the device plugin as the GPU allocation path for most clusters today, with DRA's extended-resource mapping as the
bridge when a driver is ready.

## Hands-on

```bash
bash labs/16-simulated-gpu/run-h4.sh          # Docker, kind; about 5 minutes
KEEP=1 bash labs/16-simulated-gpu/run-h4.sh   # keep the cluster h4
```

Exercises:

1. Add `distinctAttribute`-style spreading: request two small devices that must be on **different** NUMA nodes. Which
   constraint do you need, and what does the allocation show?
2. Rename `dra-1`'s pool to `aaa-1` and repeat Part 2. The scheduler is first-fit in name order: does it change the
   device or the node?
3. Give Part 13's `t-large` claim template a toleration for `handbook.example/maintenance` and repeat Part 13. What happens
   on `NoExecute`?
4. With `KEEP=1`, delete the example driver's DaemonSet while `pod0` runs, then delete `pod0`. Does the pod finish
   terminating? Compare with the documentation's advice to drain the driver last.

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Pod Pending, `cannot allocate all claims` | No device matches the class, selectors, count or constraints | `kubectl get resourceslices -o yaml`; evaluate the selector by hand |
| Pending with `CEL runtime error: no such key` | Selector reads an attribute some device lacks | `has()` or `.?` with `orValue()` |
| `ContainerCreating`, `DRA driver ... is not registered` | Driver's kubelet plugin missing on that node | Driver DaemonSet; `/var/lib/kubelet/plugins_registry` |
| High-priority pod Pending forever | No preemption for DRA resources | Quota and admission (H11); free the device |
| Pod stuck Terminating after a driver upgrade | Unprepare needs the driver | Seamless upgrades; drain the driver last |
| Pod Pending, claim not found | `resourceClaimName` must exist in the pod's namespace | Create it, or use a template |
| Admin claim rejected | Namespace lacks `resource.kubernetes.io/admin-access=true` | Label only admin namespaces |
| Old driver fails against v1.37 | It uses `v1beta1`/`v1beta2` | Upgrade the driver, or enable those API groups |
| Scheduling slows at scale | More API calls per pod; resourceclaim controller and scheduler load | Watch `workqueue_*{name="resource_claim"}`; tune controller-manager QPS |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Device plugin (H3) | Mature, every tool understands it, preemption works | Integer only; no attributes, sharing or topology in the request |
| DRA claims | Attributes, constraints, sharing, partitions, alternatives, admin access, device taints | No preemption; needs a DRA driver; more objects and control-plane work |
| DRA behind `extendedResourceName` | Old pod specs keep working; migrate per node pool | Only the count is expressible this way |
| Partitionable devices | Scheduler-aware MIG-like layouts | Beta; the driver must model counters correctly |
| Consumable capacity | Several claims share one device by quantity | Beta; accounting, not isolation |

## Production and senior notes

- **Plan for no preemption.** If GPU workloads rely on priority to evict batch jobs, DRA breaks that. Use Kueue-style
  admission and quotas (H11), or keep those pools on the device plugin until it changes.
- **Write selectors defensively.** One device without an attribute blocked a pod cluster-wide in the lab.
- **Name pools on purpose.** Allocation is first-fit in name order; drivers can steer allocation through naming.
- **Drain the DRA driver last** and prefer drivers with seamless upgrades: unprepare needs the driver.
- **Use device taints for single-GPU maintenance.** Dry-run with `effect: None`, then `NoSchedule`, then `NoExecute`.
- **Lock down who writes DeviceClasses and ResourceSlices**, and who may label namespaces for admin access.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "DRA is alpha." | Core DRA is stable since v1.35; several features around it are still beta or alpha. |
| "DRA replaces the device plugin today." | NVIDIA's DRA driver supports ComputeDomains officially, GPU allocation not yet. |
| "Higher priority will get a GPU." | Not for DRA devices: no preemption (measured). |
| "A DRA extended resource shows in node allocatable." | It did not; capacity lives in ResourceSlices (measured). |
| "A ResourceClaim is allocated when created." | Only when a pod that uses it is scheduled (measured). |
| "Consumable capacity isolates tenants." | It divides the scheduler's accounting; isolation is the driver's and hardware's job. |

## Interview section

### Say it out loud (about 60 seconds)

> DRA turns a device request into an object. Drivers publish devices with typed attributes and capacities in
> ResourceSlices; a DeviceClass names a category with CEL; a ResourceClaim or a per-pod template asks for devices with
> selectors, counts and constraints, and the scheduler allocates real devices and picks a node in the same step. On
> the node, the kubelet calls the driver's kubelet plugin to prepare the device, which hands it to the runtime through
> CDI. I measured on v1.37 what an integer cannot say: a GPU with at least 80 GiB, two on one NUMA node, a large one
> or else two small ones, one claim shared by two pods, halves of a partitioned GPU, and 32 GiB shares of one device.
> The core is stable since 1.35; partitioning and consumable capacity are beta. The big caveat is that the scheduler
> does not preempt for DRA devices; I saw a high-priority pod wait while a device-plugin GPU was preempted. Migration
> goes through a DeviceClass with an extended resource name, so pods asking for nvidia.com/gpu keep working.

### Fundamental

**Q1. Name the DRA kinds and who creates each.** ResourceSlice: the driver. DeviceClass: an admin or the driver.
ResourceClaim and ResourceClaimTemplate: the workload operator. Plus DeviceTaintRule, by admins, for maintenance.

**Q2. ResourceClaim or ResourceClaimTemplate?** A claim when pods should share devices or the claim should outlive a
pod; a template when each pod needs its own, deleted with the pod (measured).

### Senior

**Q3. What can DRA express that `nvidia.com/gpu: 2` cannot?** Device attributes and capacity in CEL; topology
constraints such as same NUMA node; alternatives in priority order; sharing one claim between pods; partitions and
capacity shares of one device; admin access to in-use devices; per-device taints. Each was measured in the lab.

**Q4. How would you migrate a fleet from the device plugin?** Install the DRA driver on one node pool, with a
DeviceClass whose `extendedResourceName` is `nvidia.com/gpu`, and remove the device plugin from that pool. Existing
pod specs schedule there through generated claims. Move workloads that need attributes to explicit claims. Watch for
the loss of preemption and for driver maturity, pool by pool.

### Staff

**Q5. A team wants to adopt DRA for its training platform. What do you check first?** Whether the vendor's driver
supports what they need (NVIDIA's supports ComputeDomains, not yet GPU allocation officially); whether their
scheduling relies on preemption; whether their batch system understands claims; the feature states they would depend
on (beta partitioning and capacity); control-plane load at their scale; and an operational story for driver upgrades,
drains and device taints.

## One-screen cheat sheet

| | |
|---|---|
| Kinds | ResourceSlice (driver) · DeviceClass (admin/driver) · ResourceClaim / Template (user) · DeviceTaintRule (admin) |
| API | `resource.k8s.io/v1`; core stable v1.35 |
| Request | class + CEL selectors + count / `All` + capacity; constraints `matchAttribute`; `firstAvailable` alternatives |
| Stable | prioritized list, admin access (v1.36); extended resource mapping, device taints, claim device status (v1.37) |
| Beta | partitionable devices, consumable capacity, binding conditions, health in pod status |
| Limit | no preemption for DRA devices (measured) |
| Migration | DeviceClass `extendedResourceName: nvidia.com/gpu`; `deviceclass.resource.kubernetes.io/<class>` |
| Node | kubelet plugin via `plugins_registry`; NodePrepare/Unprepare; CDI; `dra_operations_duration_seconds` |
| Pending | `cannot allocate all claims`; CEL `no such key`; `DRA driver ... is not registered` |

## Self-check

1. Why did the fourth prioritized-list pod stay Pending?
2. What did the scheduler do differently for the two high-priority pods in Part 10?
3. A selector works in a test cluster and fails in production with `no such key`. Why?

<details markdown="1"><summary>Answers</summary>

1. The large device left was taken and all four small devices were held by the two `two-small` allocations, so
   neither alternative fit.
2. For the device-plugin resource it preempted the low-priority pod; for the DRA device it does not preempt, so the
   high-priority pod waited.
3. Production has a device, perhaps from another driver version, without that attribute, and a CEL runtime error
   aborts scheduling for the pod. Guard with `has()` or `.?`.

</details>

## Sources

- Kubernetes: Dynamic Resource Allocation (benefits, users, no preemption).
  <https://kubernetes.io/docs/concepts/scheduling-eviction/dynamic-resource-allocation/>
- Kubernetes: DRA API Objects (kinds, prioritized list, naming and first-fit, admin access, derived attributes,
  extended resource allocation).
  <https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/dra-api/>
- Kubernetes: How DRA Works (workflow, binding conditions, node allocatable resources).
  <https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/how-dra-works/>
- Kubernetes: DRA Features (partitionable devices, compatibility groups, consumable capacity, optional node
  operations). <https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/dra-features/>
- Kubernetes: Device Taints and Tolerations.
  <https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/device-taints/>
- Kubernetes: Observability of Dynamic Resources.
  <https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/dra-observability/>
- Kubernetes: Good practices for DRA as a Cluster Admin (upgrades, drains, metrics, scale tuning).
  <https://kubernetes.io/docs/concepts/cluster-administration/dra/>
- Kubernetes: Set Up DRA in a Cluster; Allocate Devices to Workloads with DRA; Install Drivers and Allocate Devices
  with DRA (tutorial and example driver manifests).
  <https://kubernetes.io/docs/tasks/configure-pod-container/assign-resources/set-up-dra-cluster/>,
  <https://kubernetes.io/docs/tasks/configure-pod-container/assign-resources/allocate-devices-dra/>,
  <https://kubernetes.io/docs/tutorials/cluster-management/install-use-dra/>
- Kubernetes: Standard Device Attributes for DRA.
  <https://kubernetes.io/docs/reference/node/dra-standard-device-attributes/>
- kubernetes-sigs/dra-example-driver. <https://github.com/kubernetes-sigs/dra-example-driver>
- DRA Driver for NVIDIA GPUs (README: ComputeDomains, GPU allocation support status).
  <https://github.com/kubernetes-sigs/dra-driver-nvidia-gpu>
- Handbook lab: `labs/16-simulated-gpu/run-h4.sh`, `h4-devices.yaml`, `h4-example-driver.yaml`, runs 1 and 2 on
  2026-12-05 (kind v0.33.0, `kindest/node:v1.37.0`, KWOK v0.8.0, dra-example-driver v0.2.0 by digest).
