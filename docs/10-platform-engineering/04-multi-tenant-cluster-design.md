# J4 Multi-tenant cluster design

**Reading time:** 25 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [K1](../11-system-design/01-multi-tenant-kubernetes.md) (the full design walkthrough and its
measured tenant bundle); [C9](../03-kubernetes/09-resources.md) (requests, limits, throttling).

**Progress**

- [ ] I can compare tenancy models: namespaces, virtual control planes, node pools, cluster per tenant
- [ ] I can list the isolation layers and what each one does not isolate
- [ ] I can explain, with measurements, when CPU requests protect a tenant and when they do not
- [ ] I can answer "shared cluster or cluster per team?" with the factors that flip it

## Why this exists

K1 designed a multi-tenant Kubernetes platform and measured its tenant bundle: RBAC, quotas, LimitRanges,
Pod Security and NetworkPolicy, and what a tenant can still undo. This chapter takes the platform-team
view: choosing the tenancy model, and the noisy-neighbour plan, which K1 covered only from documentation.
Lab: `labs/23-platform/run-j4.sh`, 2026-12-02, runs 3 and 4 with consistent results.

## Mental model

```text
 models     namespace per tenant · virtual control plane per tenant · dedicated node pools · cluster per tenant
 layers     identity (RBAC) · admission (Pod Security, policy) · network (NetworkPolicy) · quota and limits
            · scheduling (priority, taints) · node and kernel (sandboxes, node isolation) · control plane (APF)
 shared     whatever the chosen model leaves shared is the blast radius: kernel, node, API server, etcd, DNS
 CPU        requests = weights when tenants contend for cores; limits = a ceiling; neither helps if the
            contention happens somewhere the weights do not reach
```

## How it actually works

### Tenancy models (documentation and practice)

The Kubernetes multi-tenancy documentation describes namespaces as the basic isolation unit, control-plane
virtualisation (each tenant gets its own virtual control plane on shared nodes), node isolation (nodes
dedicated to a tenant) and sandboxing (VMs or user-space kernels for untrusted code). It notes that with node
isolation the kubelet and, unless control planes are virtualised, the API server stay shared.

| Model | Isolation | Cost and effort | Fits |
|---|---|---|---|
| Namespace per team, shared nodes | Soft: RBAC, quota, policy, network; kernel and nodes shared | Cheapest, one cluster to run | Teams in one company that trust each other enough |
| Namespace + dedicated node pools | Plus node and kernel separation per tenant group | More nodes, scheduling rules (taints) | Noisy or sensitive workloads, GPU teams |
| Virtual control plane per tenant | Tenants get their own API, CRDs, cluster-admin inside | Another layer to operate | Teams that need cluster-level objects (CRDs, webhooks) |
| Cluster per tenant | Hard: separate control planes and nodes | Many clusters: upgrades, cost, fleet tooling | Untrusted tenants, compliance boundaries, very different needs |

### Isolation layers and their gaps (measured in K1)

K1 measured the namespace bundle: cross-namespace access denied, quota refusals visible only on the
ReplicaSet, Pod Security refusing privileged pods and namespace relabelling, NetworkPolicy blocking
cross-tenant traffic, and two gaps: the built-in `admin` role could delete its own NetworkPolicies (closed
with a ValidatingAdmissionPolicy), and DNS names of other tenants still resolved. Those results define what
"soft" means in the table above.

### Noisy neighbours on a shared node (measured)

Quotas cap what a tenant can reserve, not what it does to a shared node. The lab ran two tenants on one kind
node: `latency` times a fixed unit of CPU work for 12 seconds (median, p95 and max per unit), and `noisy`
runs 8 pods that each spin a CPU. The node was limited to 4 CPUs two ways, because the result depends on it:
**cpuset** (four dedicated cores, like a real 4-CPU node) and **quota** (a CPU quota of 4 CPUs spread over
the host's 32 cores).

| Scenario (median ms per work unit, two runs) | cpuset | quota |
|---|---|---|
| 1 Probe alone | 33 to 34 | 33 |
| 2 Noise BestEffort, probe BestEffort | **80 to 105** | **101 to 109** |
| 3 Noise BestEffort, probe requests 1 CPU (Burstable) | **36 to 37** | 106 to 108 |
| 4 Noise limited to 200m per pod, probe BestEffort | 36 | 36 |

What it shows:

1. **A BestEffort neighbour slowed the probe about three times** in both modes, with p95 up to five times.
2. **A CPU request protected the probe only under core contention.** The Kubernetes documentation describes
   the request as a weighting used when containers compete for CPU; the kubelet set weight 1 for BestEffort
   pods and a higher weight for the probe's Burstable class. With cpuset, nine busy threads competed for
   four cores and the weights decided who ran: the probe went back to 36 ms. With the quota, the explanation
   that fits (inferred, not traced) is that each thread had its own core, so nothing competed per core, and
   the node's whole cgroup was throttled when the quota ran out, so every thread waited equally. Real nodes resemble the cpuset case, but nested quotas (a node
   VM's CPU cap, a pod inside a capped parent) behave like the quota case.
3. **Limits on the noisy tenant helped in both modes**, because they cap its consumption directly.

A lab detail: the first version of the probe measured under a second of work and saw almost no slowdown
under cpuset; only a longer probe showed it. Short benchmarks can hide contention.

So the noisy-neighbour plan is layered: every workload sets **requests** (LimitRange defaults, K1) so the
scheduler and the kernel can protect it; **limits** on tenants that are bursty or untrusted; **priority
classes** for critical workloads; **dedicated node pools** for heavy tenants; and **API Priority and
Fairness** for the control plane (C4). Network and disk I/O are not covered by quotas at all; node isolation
is the documented answer there.

### Shared cluster or cluster per team? (practice)

| Factor | Pushes towards shared | Pushes towards separate |
|---|---|---|
| Trust | Internal teams, same security boundary | External customers, regulated data |
| Needs | Standard workloads on the golden path | Own CRDs, webhooks, kernel settings, versions |
| Scale | Many small teams | Few large teams that fill clusters |
| Blast radius | Acceptable for the business | One tenant's incident must not touch others |
| Operations | Small platform team | Fleet tooling exists (GitOps, cluster API, policy everywhere) |

A common answer: shared clusters per environment and region for most teams, dedicated node pools for heavy
or sensitive ones, separate clusters for regulatory or hard-isolation boundaries, all built from the same
templates so the number of clusters is cheap to grow.

## Hands-on

```bash
bash labs/23-platform/run-j4.sh        # about 10 minutes; Docker, kind, kubectl; KEEP=1 keeps j4
bash labs/21-system-design/run-k1.sh   # K1's tenant bundle
```

Exercises:

1. Add a PriorityClass to the probe and a lower one to the noise. Does scheduling priority change CPU time?
   (Hint: priority affects scheduling and eviction, not the kernel's weights.)
2. Give the noisy pods requests of 500m each without limits. What happens in each mode?

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Latency spikes when another team deploys | BestEffort or under-requested pods beside a heavy tenant | Requests everywhere (LimitRange defaults); limits on bursty tenants |
| Requests set, still slowed | Contention in a parent quota, not per core | Remove nested quotas or isolate on dedicated nodes |
| One tenant's controller slows the API for all | Shared API server | API Priority and Fairness; object-count quotas |
| A tenant needs a CRD or webhook | Namespace model cannot grant cluster objects | Virtual control plane or own cluster |
| Disk or network contention | Not covered by quotas | Node isolation |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Requests without limits | Bursting into idle CPU | Relies on weights; no ceiling |
| Limits everywhere | Predictable ceilings | Throttling at low average use (C9) |
| Dedicated node pools | Kernel and node isolation | Lower utilisation, more scheduling rules |
| Cluster per tenant | Hard isolation | Fleet cost and toil |

## Production and senior notes

- **Default requests through LimitRanges** so no tenant pod is BestEffort by accident.
- **Watch throttling and run-queue metrics** per tenant, not only CPU usage.
- **Make the tenancy model a product decision** (J1): publish what is shared, what is isolated, and how a
  team moves to a dedicated pool or cluster.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Quotas prevent noisy neighbours." | They cap reservations; a BestEffort spinner still tripled the probe's latency (measured). |
| "CPU requests always protect a workload." | Only when tenants contend for the same cores; under a parent quota they did nothing (measured). |
| "Node isolation means nothing is shared." | The API server, etcd and DNS still are, unless the control plane is virtualised. |

## Interview section

### Say it out loud (about 60 seconds)

> I choose the tenancy model from trust, needs and blast radius: namespaces on shared nodes for internal
> teams, dedicated node pools for heavy or sensitive ones, a virtual control plane when a tenant needs its
> own CRDs, and separate clusters for hard boundaries. The namespace bundle is RBAC, quota, LimitRange, Pod
> Security, NetworkPolicy and a guard so tenants cannot undo it. For noisy neighbours I measured a busy
> tenant tripling another tenant's latency; a CPU request restored it when they competed for the same cores,
> but not when the node sat under a parent CPU quota, while limits on the noisy tenant helped either way.

### Fundamental

**Q1. What do requests and limits do for CPU?** Requests become scheduler reservations and kernel weights
under contention; limits become a CFS quota ceiling.

### Senior

**Q2. Shared cluster or cluster per team?** Shared by default for trusted internal teams with standard
needs; separate for untrusted tenants, regulation, cluster-level needs or unacceptable blast radius; node
pools in between.

**Q3. What is your noisy-neighbour plan?** Default requests, limits on bursty tenants, priority classes,
dedicated pools for heavy tenants, API Priority and Fairness, node isolation for I/O, and per-tenant
throttling metrics.

### Staff

**Q4. A tenant complains their p99 doubled when another team launched. Investigate.** Check the pods'
QoS classes and requests, node CPU saturation and throttling, whether the node has a parent quota, and
API server latency; fix with requests or limits, a dedicated pool, or by moving the noisy workload.

## One-screen cheat sheet

| | |
|---|---|
| Models | namespace · node pools · virtual control plane · cluster per tenant |
| Bundle (K1) | RBAC, quota, LimitRange, Pod Security, NetworkPolicy, guard VAP |
| Noise (lab) | BestEffort neighbour: ~3x median; request fixes it under cpuset, not under a parent quota; limits fix both |
| Plan | default requests, limits, priority, pools, APF, node isolation for I/O |

## Self-check

1. Why did the CPU request protect the probe in one mode and not the other?
2. Which gap remains with node isolation but no virtual control plane?

<details markdown="1"><summary>Answers</summary>

1. Requests act as weights when threads compete for the same cores (cpuset). Under a parent CPU quota
   spread over many cores, each thread had its own core and the parent was throttled as a whole, so weights
   never applied.
2. The shared API server and etcd (and DNS): one tenant can still affect others through the control plane.

</details>

## Sources

- Kubernetes docs: Multi-tenancy (namespaces, control-plane virtualisation, node isolation, sandboxing).
  <https://kubernetes.io/docs/concepts/security/multi-tenancy/>; Resource management for pods and
  containers (CPU request as a weighting, limits as throttling).
  <https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/>
- Handbook: [K1](../11-system-design/01-multi-tenant-kubernetes.md), [C9](../03-kubernetes/09-resources.md),
  [C4](../03-kubernetes/04-api-server.md).
- Handbook lab: `labs/23-platform/run-j4.sh` (kind with Kubernetes 1.37.0, `python:3.14.10-slim`,
  `busybox:1.37`, Docker Desktop on WSL2 with 32 host CPUs; 2026-12-02).
