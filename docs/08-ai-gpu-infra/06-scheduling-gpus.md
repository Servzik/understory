# H6 Scheduling GPUs: bin-packing, topology, gang scheduling

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [H3](03-gpus-in-kubernetes.md) (GPU resources and fragmentation),
[C6](../03-kubernetes/06-scheduler.md) (the scheduler).

**Progress**

- [ ] I can explain why the default scheduler spreads GPU pods and what that costs
- [ ] I can configure a bin-packing scheduler profile for GPUs
- [ ] I can explain the gang deadlock and how gang scheduling prevents it, natively and with Kueue or Volcano
- [ ] I can say where topology matters: between nodes (racks, NVLink domains) and inside a node (NUMA)

## Why this exists

H3 found fragmentation: free GPUs spread thinly enough that a large pod cannot run. H6 asks where it comes from and
what else the default scheduler gets wrong for GPU work:

- Why does spread scoring waste GPUs?
- What is gang scheduling, and why does the default scheduler deadlock without it?
- Why does topology matter for training?

The default scheduler places one pod at a time and prefers empty nodes. That suits web services and fails
distributed training in two ways: it fragments GPUs, and it half-places jobs that are useless until every worker
runs. Kubernetes v1.37 has a native answer for the second, the Workload API with PodGroups and gang scheduling, in
beta and off by default. This chapter measures all of it on KWOK fake nodes. Lab: `labs/16-simulated-gpu/run-h6.sh`,
runs 1 and 2 on 2026-12-05, 15/15 checks each.

## Mental model

```text
 one pod at a time (default)                      a group at a time (gang)
 ───────────────────────────                      ────────────────────────
 filter nodes → score → bind, per pod             wait until minCount pods exist (quorum)
 score prefers least-allocated nodes (spread)     find placements for the whole group (optionally in one rack)
 job A pod 1, job B pod 1, job A pod 2, ...       bind all of them, or none
 → partial jobs, fragmented GPUs                  → whole jobs, or a clean wait

 between nodes: racks, NVLink/IB domains (labels; topology-aware gangs)
 inside a node: NUMA alignment of CPUs and GPUs (kubelet Topology Manager)
```

## How it actually works

### Spread scoring (documentation, measured)

The scheduler's NodeResourcesFit plugin scores nodes with a strategy: `LeastAllocated` favours empty nodes (spread),
`MostAllocated` and `RequestedToCapacityRatio` favour full ones (bin-packing), each with per-resource weights that may
include extended resources like `nvidia.com/gpu`. Other score plugins take part too, among them PodTopologySpread
and NodeResourcesBalancedAllocation; the lab's bin-packing profile turns those two off so that utilisation decides.

Measured on four KWOK nodes with 8 GPUs each, sixteen pods asking for 1 GPU (and 1 CPU, 1 GiB), identical in both runs:

| Scheduler | Placement | Then a pod asking for 8 GPUs |
|---|---|---|
| default | 4 GPUs on each of the 4 nodes | Pending: `4 Insufficient nvidia.com/gpu`, with 16 GPUs free |
| `bin-packing` profile | 8 and 8 on two nodes, two nodes empty | Running |

Spreading left no node with 8 free GPUs. The second scheduler is a stock `kube-scheduler` deployed as in the
Kubernetes task "Configure Multiple Schedulers", with one profile:

```yaml
profiles:
  - schedulerName: bin-packing
    plugins:
      score:
        disabled: [{name: PodTopologySpread}, {name: NodeResourcesBalancedAllocation}]
    pluginConfig:
      - name: NodeResourcesFit
        args:
          scoringStrategy:
            type: MostAllocated
            resources: [{name: nvidia.com/gpu, weight: 5}, {name: cpu, weight: 1}, {name: memory, weight: 1}]
```

Pods choose it with `spec.schedulerName: bin-packing`. In production the same profile usually goes into the main
scheduler's configuration, for GPU node pools or for all of them. Bin-packing also leaves whole nodes empty, which the
cluster autoscaler can remove; spread leaves a little on every node.

### The gang deadlock (measured)

Two jobs, each with eight workers of 4 GPUs: each job needs the whole 32-GPU cluster. Their pods were created
interleaved, as two controllers would create them. Measured in both runs:

- **Without gangs:** job A had 4 of 8 workers bound, job B 4 of 8, and all 32 GPUs were in use. Neither job can
  start: a distributed training job's workers wait for all their peers. Both hold half the cluster, forever, unless
  someone intervenes. That is the deadlock.
- **With gangs:** one job had 8 of 8 bound, the other 0 of 8, and its PodGroup reported
  `PodGroupInitiallyScheduled=False (Unschedulable)`, with the message `minCount (8) cannot be satisfied`. After the
  first job's pods were deleted, the waiting job was fully bound 3.0 and 2.1 seconds later.

### Gang scheduling in v1.37 (documentation, measured)

The Workload API (`scheduling.k8s.io/v1beta1`) is beta in v1.37 and **disabled by default**: it needs the
`GenericWorkload` feature gate on all components and the API group enabled. The lab's kind config turned both on, and
the API server then served `PodGroup` and `Workload`.

- A **Workload** is a long-lived policy template: up to 8 PodGroupTemplates, each with a policy, `basic` or
  `gang: {minCount: N}`, and optional priority and disruption mode. The Job controller is the only built-in
  controller that creates PodGroups from it.
- A **PodGroup** is the runtime unit. Pods join it with `spec.schedulingGroup.podGroupName`, which is immutable. Its
  status condition `PodGroupInitiallyScheduled` reports the first scheduling decision only.
- With a gang policy, the scheduler holds the group's pods in PreEnqueue until the PodGroup exists and at least
  `minCount` pods have been created. It then makes one placement decision for the group and binds only if at least
  `minCount` pods fit; otherwise none are bound and they wait.

Measured: with `minCount: 4` and three pods created, none was bound after 10 seconds, and the pods had no scheduling
condition at all, because the scheduler had not tried yet. The fourth pod released the group: all four were bound
about 0.55 seconds after it was created (both runs).

**Workload-aware preemption** (beta, same gate) treats a PodGroup as one preemptor. It looks for victims across the
whole cluster rather than node by node, and ranks units by priority, then PodGroup over single pod, then group size,
then start time. Not measured here.

Before v1.37, and in most production clusters today, gang scheduling comes from add-ons: Kueue admits a whole
workload only when its quota and capacity are available (H11), and Volcano and YuniKorn schedule pod groups in their
own schedulers (H12).

### Topology between nodes (documentation, measured)

Distributed training moves gradients between every GPU each step (H9), so it cares which nodes its workers land on:
the same NVLink domain, the same leaf switch, the same rack. Kubernetes knows topology only as node labels. Two tools:

- **Pod affinity** on a topology key keeps a job's pods together, but pod by pod, with no guarantee the whole job fits
  in one domain.
- **Topology-aware workload scheduling** (alpha in v1.36, `TopologyAwareWorkloadScheduling` gate) adds
  `schedulingConstraints.topology` to a PodGroup. With a gang policy, the scheduler simulates the whole group per
  domain and guarantees that at least `minCount` pods fit in one domain before binding. Placements are scored with
  `MostAllocated` and by how many pods fit. It does not preempt.

Measured, two racks of two nodes (16 GPUs per rack), pods of 4 GPUs:

| Request | Result |
|---|---|
| 4 pods, default scheduler, no group | spread across both racks (3 nodes in run 1, 2 in run 2) |
| Gang of 4, constrained to `topology.example.com/rack` | all four in one rack, 2 per node, filling it |
| Gang of 5 (20 GPUs), constrained to a rack | none bound: `0/2 placements are available ... minCount (5) cannot be satisfied: 4 scheduled` |
| Gang of 5 without the constraint | all five bound across both racks |

The third row is the trade-off to explain in interviews: the constraint refuses a placement that exists, because a
job spread across racks would run slower than its owner expects.

### Topology inside a node (documentation)

On a multi-socket GPU server, a GPU, the NIC next to it and the CPU cores that feed it should share a NUMA node. The
kubelet's **Topology Manager** (stable since v1.27) collects hints from the CPU Manager and the Device Manager. Its
policy (`none` by default, `best-effort`, `restricted`, `single-numa-node`) decides whether a pod whose resources
cannot be aligned is admitted. The scope is `container` by default; `pod` aligns all of a pod's containers together.
It handles at most 8 NUMA nodes unless `max-allowable-numa-nodes` is raised. Device plugins contribute through the
device manager. Their optional `GetPreferredAllocation` call (H3) lets a GPU plugin pick GPUs that are well connected
to each other. DRA expresses the same thing in the claim, with `matchAttribute` on `resource.kubernetes.io/numaNode`
or `pcieRoot` (H4). Not measured: KWOK nodes have no NUMA.

## Hands-on

```bash
bash labs/16-simulated-gpu/run-h6.sh          # Docker, kind; about 5 minutes; no GPU needed
KEEP=1 bash labs/16-simulated-gpu/run-h6.sh   # keep the cluster h6
```

Exercises:

1. Change the bin-packing profile's `nvidia.com/gpu` weight to 0 and re-enable PodTopologySpread. How do sixteen
   1-GPU pods land now?
2. Create the two gang jobs with `minCount: 4` instead of 8. What happens, and is that what a training job wants?
3. Give job B a higher PriorityClass on its PodGroup and create it after job A is running. Does workload-aware
   preemption evict job A whole?
4. Replace the PodGroup topology constraint with required pod affinity on the rack label and repeat the gang of 5.

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Large GPU pods Pending with plenty of GPUs free | Spread scoring fragments nodes | `MostAllocated` with GPU weight for GPU pools; node pools by pod size |
| Two training jobs both "running" but neither progressing | Partial placement without gangs | Gang scheduling (PodGroups, Kueue, Volcano) |
| Gang pods Pending with no scheduling condition | Quorum not met: fewer than `minCount` pods exist | Check the controller created all pods; check `minCount` |
| PodGroup `Unschedulable` though the cluster has room | Topology constraint: no single domain fits it | Smaller gang, larger domains, or drop the constraint |
| `schedulingGroup` rejected or ignored | `GenericWorkload` gate or `scheduling.k8s.io/v1beta1` not enabled | Feature gates on every component; runtime config |
| Training slower on some runs | Workers landed across racks or NUMA nodes | Topology constraint or affinity; Topology Manager policy |
| Cluster autoscaler never removes GPU nodes | Spread leaves one small pod on every node | Bin-pack; consolidate |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Default spread | Resilience for replicated services | GPU fragmentation; nodes never empty |
| Bin-packing profile | Room for large pods; empty nodes to scale down | Hot nodes; a node failure hits more pods |
| Native gang (v1.37 beta) | In-tree, one scheduler, PodGroup status | Off by default; only Job creates PodGroups; new |
| Kueue (H11) | Quotas, queues, fair sharing, admission all-or-nothing; works with the default scheduler | Another controller; admission, not placement |
| Volcano / YuniKorn (H12) | Mature gang scheduling, queues | A second scheduler for those pods |
| Topology constraint | Fast collectives | Refuses placements that exist; fragmentation per domain |

## Production and senior notes

- **Give GPU pools a bin-packing profile.** Spread is the right default for web services and the wrong one for GPUs.
- **Never run multi-pod training without gangs.** Without them, two jobs can hold the cluster at half each.
- **Decide where gangs live.** Admission (Kueue) and placement (native PodGroups or Volcano) solve different halves;
  large platforms use both.
- **Model topology as labels you trust.** Rack, NVLink domain and leaf switch labels must be correct, or constraints
  pack jobs into the wrong place.
- **Watch the waiting.** A gang that never fits is quiet: alert on PodGroups `Unschedulable` for longer than a job's
  tolerance.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "The scheduler packs GPUs efficiently." | The default spreads (measured): an 8-GPU pod was Pending with 16 GPUs free. |
| "Gang scheduling needs Volcano." | v1.37 has native PodGroups and gang scheduling, beta and off by default; add-ons remain common. |
| "minCount lower than the job size is safer." | It lets a partial job start, which for synchronous training is waste. |
| "Topology constraints only help." | They refuse placements: a 5-pod gang stayed Pending with 32 GPUs free (measured). |
| "NUMA alignment is the scheduler's job." | It is the kubelet's Topology Manager, per node. |

## Interview section

### Say it out loud (about 60 seconds)

> The default scheduler places one pod at a time and prefers the least-allocated node. For GPUs that fragments. I
> measured sixteen 1-GPU pods spread four per node over four 8-GPU nodes, and an 8-GPU pod then stayed Pending with
> 16 GPUs free. A second scheduler profile with MostAllocated weighted on nvidia.com/gpu packed them onto two nodes,
> and the big pod ran. The second problem is partial placement. Two jobs that each needed the whole cluster each got
> four of eight workers, which is a deadlock for synchronous training. Gang scheduling fixes it: with v1.37's beta
> PodGroups and a minCount of 8, one job got all eight and the other waited, then ran two to three seconds after the
> first finished. Add topology: a PodGroup can be constrained to one rack, which put all workers in one rack and refused a
> job too big for any rack. Inside the node, the kubelet's Topology Manager aligns GPUs and CPUs on NUMA nodes.

### Fundamental

**Q1. Why does spread scoring waste GPUs?** It leaves free GPUs scattered across nodes, so pods that need many GPUs
on one node cannot fit, and no node ever empties for the autoscaler to remove.

**Q2. What is gang scheduling?** All-or-nothing placement of a group: either at least `minCount` pods are bound
together, or none are, and they wait without holding resources.

### Senior

**Q3. Why does the default scheduler deadlock distributed training?** It binds pods individually as they come. Two
jobs whose pods arrive interleaved each get part of the capacity. Each holds GPUs while waiting for peers that cannot
be placed: 4 of 8 each, measured.

**Q4. How would you configure bin-packing for GPU nodes?** A scheduler profile with NodeResourcesFit `MostAllocated`,
`nvidia.com/gpu` weighted above CPU and memory, and the spreading score plugins disabled for that profile. Then route
GPU pods to it by `schedulerName`, or make it the default for GPU pools.

### Staff

**Q5. Design scheduling for a shared training cluster with racks of NVLink-connected nodes.** Kueue for team quotas
and all-or-nothing admission. Gang placement through PodGroups (or Volcano where the add-on is in place), with a
topology constraint on the NVLink domain label for jobs that need it and on the rack for the rest. A bin-packing
profile for GPU pools, and node pools sized to common job shapes. The Topology Manager runs `single-numa-node` or
`restricted` on the nodes. Monitoring covers waiting gangs, fragmentation (largest free block per pool) and
utilisation per domain.

## One-screen cheat sheet

| | |
|---|---|
| Spread | default LeastAllocated + PodTopologySpread → 4/4/4/4 → 8-GPU pod Pending (measured) |
| Pack | profile: NodeResourcesFit MostAllocated, `nvidia.com/gpu` weight 5, spread scorers off → 8/8/0/0 |
| Deadlock | two whole-cluster jobs, no gang → 4/8 each (measured) |
| Gang (v1.37 beta, off) | `GenericWorkload` gate + `scheduling.k8s.io/v1beta1`; PodGroup `gang.minCount`; pod `schedulingGroup.podGroupName` |
| Quorum | pods held until minCount exist; 4th pod → all bound in about 0.55 s |
| Topology | PodGroup `schedulingConstraints.topology` (alpha) → one rack; refuses gangs too big for a domain |
| Node | Topology Manager: none / best-effort / restricted / single-numa-node; scope container or pod |
| Add-ons | Kueue (admission, H11), Volcano / YuniKorn (H12) |

## Self-check

1. Why did the 8-GPU pod fail with the default scheduler but run with the bin-packing profile?
2. In Part 3, why did the losing job's pods not take the GPUs left over?
3. What did the rack-constrained gang of 5 trade away?

<details markdown="1"><summary>Answers</summary>

1. The default left 4 free GPUs on every node; the bin-packing profile filled two nodes and left two empty.
2. There were none: the winning job used all 32 GPUs. Had some been left, the gang still binds nothing unless
   `minCount` pods fit.
3. A placement that existed across two racks: it preferred waiting to running spread out.

</details>

## Sources

- Kubernetes: Resource Bin Packing (MostAllocated, RequestedToCapacityRatio, extended resource weights).
  <https://kubernetes.io/docs/concepts/scheduling-eviction/resource-bin-packing/>
- Kubernetes: Configure Multiple Schedulers. <https://kubernetes.io/docs/tasks/extend-kubernetes/configure-multiple-schedulers/>
- Kubernetes: Gang Scheduling. <https://kubernetes.io/docs/concepts/scheduling-eviction/gang-scheduling/>
- Kubernetes: Workload API; PodGroup API; Scheduling Group.
  <https://kubernetes.io/docs/concepts/workloads/workload-api/>,
  <https://kubernetes.io/docs/concepts/workloads/podgroup-api/>,
  <https://kubernetes.io/docs/concepts/workloads/pods/scheduling-group/>
- Kubernetes: Topology-Aware Workload Scheduling (concept and API).
  <https://kubernetes.io/docs/concepts/scheduling-eviction/topology-aware-scheduling/>,
  <https://kubernetes.io/docs/concepts/workloads/workload-api/topology-aware-scheduling/>
- Kubernetes: Workload-Aware Preemption. <https://kubernetes.io/docs/concepts/scheduling-eviction/workload-aware-preemption/>
- Kubernetes: Control Topology Management Policies on a node. <https://kubernetes.io/docs/tasks/administer-cluster/topology-manager/>
- Handbook lab: `labs/16-simulated-gpu/run-h6.sh`, `h6-kind.yaml`, `h6-binpack-scheduler.yaml`, runs 1 and 2 on
  2026-12-05 (kind v0.33.0, `kindest/node:v1.37.0`, KWOK v0.8.0).
