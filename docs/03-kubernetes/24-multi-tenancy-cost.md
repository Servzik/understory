# C24 Multi-tenancy and cost

**Reading time:** 25 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [C19](19-rbac-identity.md), [C20](20-pod-security-secrets.md), [C15](15-networkpolicy.md);
the measured groundwork is spread across [K1](../11-system-design/01-multi-tenant-kubernetes.md) (the tenant bundle
and what a namespace `admin` can undo), [J4](../10-platform-engineering/04-multi-tenant-cluster-design.md) (noisy
neighbours, models), [J7](../10-platform-engineering/07-cost-showback-chargeback.md) (cost allocation),
[C4](04-api-server.md) (API Priority and Fairness) and [C6](06-scheduler.md) (preemption).

**Progress**

- [ ] I can say what a namespace isolates and what it does not
- [ ] I can make quotas work: requests, defaults, object counts, priority classes
- [ ] I can say what a virtual cluster adds, and what still has to be isolated on the host
- [ ] I can choose namespace, virtual cluster or cluster per tenant, and defend it
- [ ] I can attribute shared and idle cost

## Why this exists

"Multi-tenancy" in an interview means: *what isolation does a namespace not give? when do you need separate
clusters? how do you attribute shared cost?* Most of the measurements already exist in this handbook (see the
prerequisites); this chapter ties them together from the Kubernetes side and adds three that were missing:
quota behaviour in a tenant namespace, who may use high priority classes, and what a virtual cluster does and
does not isolate. Lab: `labs/05-kubernetes-internals/run-c24.sh`, 2026-12-02, runs 4 and 5 passed on fresh clusters with identical results apart from generated names and memory
(runs 1 to 3 exposed lab bugs: a shell function called through `sh -c`, the client version printed instead of
the server's, and priority tests refused for quota rather than priority).

## Mental model

```text
 shared by every tenant in one cluster:  API server + etcd, nodes + kernel, CNI network, DNS, cluster-scoped objects
 namespace bundle (soft tenancy):        RBAC, ResourceQuota, LimitRange, NetworkPolicy, Pod Security, labels for cost
   gaps: cluster-scoped objects (CRDs, webhooks, PriorityClasses), kernel, node resources beyond requests, API load
 virtual control plane (vcluster):       own API server, CRDs, namespaces, version; pods still run on host nodes
 cluster per tenant (hard tenancy):      separate control planes and nodes; fleet cost and toil
 cost:                                   allocate max(request, usage); show idle and shared costs explicitly
```

## How it actually works

### What the Kubernetes docs call isolation (documentation)

The multi-tenancy concept page separates **control plane isolation** (RBAC, quotas, API fairness, and
virtual control planes) from **data plane isolation** (network policies, storage, sandboxing with VMs or
user-space kernels, and node isolation), and notes that a namespace is the unit most of these attach to. K1
measured the bundle; the points below fill in the quota and priority details and the virtual control plane.

### Quotas in a tenant namespace (measured)

Namespace `team-a` had a ResourceQuota of `requests.cpu: 1`, `limits.cpu: 2`, memory 1Gi/2Gi, `pods: 10` and
`count/configmaps: 5`:

| Step | Result |
|---|---|
| Pod with no requests or limits | Refused: `pods "nolimits" is forbidden: failed quota: team-a: must specify limits.cpu for: c; limits.memory for: c; requests.cpu for: c; requests.memory for: c` |
| Same pod after a LimitRange (default request 100m/64Mi, limit 200m/128Mi) | Admitted; injected `{"limits":{"cpu":"200m","memory":"128Mi"},"requests":{"cpu":"100m","memory":"64Mi"}}` |
| Deployment of 8 replicas at 200m | **4 pods** created; quota used 900m of 1 CPU requested, 5 pods; ReplicaSet event `exceeded quota: team-a, requested: requests.cpu=200m, used: requests.cpu=900m, limited: requests.cpu=1` |
| Five ConfigMaps | cm1 to cm4 created, **cm5 refused**: `kube-root-ca.crt`, created in every namespace, already counted (`exceeded quota: team-a, requested: count/configmaps=1, used: count/configmaps=5, limited: count/configmaps=5`) |

Three practical lessons. A CPU or memory quota makes requests **mandatory**, so a quota without a LimitRange
breaks every chart that omits them; ship both together. A Deployment that exceeds quota does not fail: it runs
with fewer pods, and the only signal is a `FailedCreate` event on the ReplicaSet, so alert on quota usage near
the limit. Object-count quotas include objects the platform creates for the tenant.

### Who may use a high priority class (measured)

PriorityClasses are cluster-scoped, so a namespace bundle cannot restrict them. On a default API server, a
tenant pod in `team-a` could use:

| priorityClassName | Default API server |
|---|---|
| `platform-critical` (value 1,000,000, meant for the platform) | **Admitted** |
| `system-cluster-critical` | **Admitted** |
| `system-node-critical` | **Admitted** |

A tenant that can pick a higher priority can preempt other tenants' pods (C6 measured preemption, PDBs only best
effort). The documented fix is the ResourceQuota admission configuration "limit PriorityClass consumption by
default": the API server admits pods at the listed classes only in namespaces that have a quota covering that
scope. With `limitedResources` for `platform-critical` (cluster `c24-limited`, `c24/admission.yaml`):

| Pod | Limited API server |
|---|---|
| `platform-critical` in `team-a` | Refused: `insufficient quota to match these scopes: [{PriorityClass In [platform-critical]}]` |
| `platform-critical` in `platform` (which has a quota scoped to that class) | Admitted |
| No priority class in `team-a` | Admitted |

The lab limited only its own class. Adding `system-*` classes to the list would also require a matching quota in
`kube-system` before control plane pods are created, which is why managed platforms set this up for you or you
enforce it with an admission policy instead (for example a ValidatingAdmissionPolicy that allows only a list of
classes per namespace label, F4).

### A virtual cluster per tenant (measured)

vcluster (chart 0.38.0) ran tenant `team-b`'s control plane as a pod in host namespace `vc-team-b`:

| Question | Result |
|---|---|
| Kubernetes version | Host API server v1.37.0; virtual API server v1.36.6: the tenant can run a different version |
| Tenant's rights inside | `kubernetes-super-admin ["system:masters","system:authenticated"]`: cluster-admin of its own API |
| Node as the tenant sees it | `c24-control-plane os=Fake Kubernetes Image kernel=4.19.76-fakelinux` |
| A CRD and a namespace created inside | Exist inside; on the host **not found** |
| Where the tenant's pods run | On the host node, in `vc-team-b`, renamed: `coredns-...-x-kube-system-x-team-b`, `team-b-0`, `web-...-x-shop-x-team-b`, `web-...-x-shop-x-team-b` |
| Tenant pod to a pod in another host namespace | **HTTP/1.1 200** (no NetworkPolicy on the host) |
| Privileged, `hostPID` pod created inside; host namespace without Pod Security | **Ran on the host node** (phase=Running privileged=true hostPID=true) |
| The same after `pod-security.kubernetes.io/enforce=baseline` on `vc-team-b` | Pending inside; `Error syncing to host cluster: create object: pods "priv2" is forbidden: violates PodSecurity "baseline:latest": host namespaces (hostPID=true), privileged (container "c" must not set securityContext....` |
| Cost of the virtual control plane | The `syncer` container: 333 to 340 MiB working set (runs 4 and 5) |

So a virtual cluster solves **control plane** tenancy: tenants get CRDs, webhooks, cluster-scoped objects,
cluster-admin and their own version without touching the host's API. It does not, by itself, solve **data
plane** tenancy: the pods are ordinary host pods, so the host namespace still needs Pod Security, NetworkPolicy,
quotas and, for untrusted tenants, node isolation or sandboxing. vCluster's own docs say its open-source default
is shared nodes, suited to internal trusted tenants, and that dedicated ("private") nodes for customer-facing or
regulated tenants need a licence; they also describe 0.38 as a limited-availability release.

### Choosing the model (practice, with the measurements)

| Need | Namespace bundle | Virtual cluster | Cluster per tenant |
|---|---|---|---|
| Teams on the golden path, same trust | Fits | Overkill | Overkill |
| Own CRDs, webhooks, operators, versions | Cannot | Fits | Fits |
| Untrusted code or customers | Not enough alone | Not enough alone (host pods, shared kernel) | Fits, or add sandboxing and dedicated nodes |
| Noisy neighbours (CPU, API) | Requests, limits, APF (J4, C4) | Same, plus its own API server | Isolated |
| Compliance boundary | Rarely accepted | Depends on node isolation | Usually required |
| Cost per tenant | Lowest | One control-plane pod (about 340 MiB here) | A full control plane and nodes |

### Attributing shared cost (measured in J7, documentation)

J7 priced one node three ways: by requests a BestEffort team paid nothing, by usage an idle over-requester paid
nothing, and by `max(request, usage)` both paid for what they took and idle fell to 4% (against 37% by requests and
58% by usage). That is
the OpenCost specification's rule for workload cost (`max(request, usage)` for resources with allocation costs),
and the specification treats idle, shared workload (such as `kube-system`) and overhead costs as separate buckets
an organisation may distribute. Practice that follows: label every namespace with a team and cost centre (part
of the bundle), show idle as its own line rather than hiding it in rates, and decide openly how platform and
virtual control plane costs are shared.

## Hands-on

```bash
bash labs/05-kubernetes-internals/run-c24.sh   # about 8 minutes; Docker, kind, kubectl, helm; KEEP=1 keeps both clusters
```

Exercises:

1. Add a quota scoped to `BestEffort` pods (`scopes: [BestEffort]`, `pods: 0`) in `team-a`. What happens to a pod without requests now?
2. Write a ValidatingAdmissionPolicy that refuses `priorityClassName` values not listed in a namespace label.
3. Add a default-deny NetworkPolicy in `vc-team-b` on the host and repeat the tenant-to-host test.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Every chart fails with `must specify requests` | CPU/memory quota without a LimitRange | Ship LimitRange defaults with the quota |
| Deployment "deployed" but short of replicas | Quota exceeded; only a ReplicaSet event | Alert on quota usage; show it in the developer portal |
| A tenant's pods preempt others | Tenant used a high PriorityClass | Limit class consumption (admission config or policy) |
| Tenant asks for a CRD or webhook | Namespace model cannot grant cluster objects | Virtual cluster or own cluster |
| Virtual-cluster tenant reaches other namespaces | Pods are host pods | NetworkPolicy on the host namespace |
| Privileged pod from a virtual cluster on a host node | No Pod Security on the host namespace | Enforce baseline or restricted on the host namespace |
| Cost report blames the wrong team | Allocation by requests or by usage only | `max(request, usage)`, idle as its own line |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Namespace bundle | Cheap, one cluster | Soft isolation; no cluster-scoped objects |
| Virtual clusters | Tenant API freedom, versions, fast to create | A control-plane pod per tenant; data plane still shared |
| Dedicated node pools | Kernel and node separation | Lower utilisation |
| Sandboxed runtimes (gVisor, Kata) | Kernel isolation on shared nodes | Performance and compatibility costs |
| Cluster per tenant | Hard isolation | Fleet tooling, cost, upgrades times N |

## Production and senior notes

- **Make the bundle the only way to get a namespace**, and protect it from tenant edits (K1).
- **Cluster-scoped objects are where soft tenancy leaks**: PriorityClasses, CRDs, webhooks, StorageClasses,
  IngressClasses. Decide who owns each.
- **A virtual cluster is a control plane product**: back it up, upgrade it, and harden the host namespace under it.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "A quota stops a Deployment from deploying." | It deployed 4 of 8 pods, with only an event (measured). |
| "System priority classes are reserved for kube-system." | A tenant pod used `system-node-critical` on a default API server (measured). |
| "A virtual cluster isolates tenants completely." | Its pods ran on the host, reached other namespaces, and ran privileged until Pod Security was enforced (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> A namespace gives me RBAC, quotas, LimitRanges, network policy and Pod Security, but not the API server, etcd,
> nodes, kernel or cluster-scoped objects. Quotas need LimitRange defaults, because in a lab a CPU quota made a pod
> without requests fail, and a Deployment over quota just ran with 4 of 8 pods. PriorityClasses are cluster-scoped:
> a tenant could use system-node-critical until I limited classes with the ResourceQuota admission configuration.
> For tenants who need CRDs or their own version I use virtual clusters, but their pods are host pods, so the host
> namespace still needs Pod Security and network policy: without them a privileged pod from inside ran on the node.
> Separate clusters for untrusted or regulated tenants. Cost by max of request and usage, with idle shown.

### Fundamental

**Q1. What does a namespace not isolate?** The API server and etcd, nodes and the kernel, the network unless
policy says so, DNS, and cluster-scoped objects.

### Senior

**Q2. A team's Deployment shows 4 of 8 replicas and no errors. Why?** Quota: the ReplicaSet's `FailedCreate`
events say `exceeded quota`.

**Q3. Virtual cluster or separate cluster?** Virtual for API freedom between trusted tenants on shared nodes;
separate (or dedicated nodes plus sandboxing) when the data plane must be isolated.

### Staff

**Q4. Design tenancy for 40 internal teams and 3 external customers.** Namespace bundles for most teams, virtual
clusters for teams that need cluster objects, dedicated clusters or private nodes for the customers; limit
priority classes and other cluster-scoped objects; quotas with defaults and alerts; cost by `max(request, usage)`
with idle and platform shown separately.

## One-screen cheat sheet

| | |
|---|---|
| Namespace gaps | API server, etcd, nodes, kernel, network (without policy), cluster-scoped objects |
| Quota | CPU/memory quota makes requests mandatory; pair with LimitRange; over quota = fewer pods + event |
| Object counts | `count/configmaps` includes `kube-root-ca.crt` |
| Priority classes | Cluster-scoped; tenants can use any by default; limit with ResourceQuota admission config |
| vcluster | own API, CRDs, version; pods on host (renamed); host needs Pod Security + NetworkPolicy |
| Cost | `max(request, usage)`; idle, shared and overhead as separate lines |

## Self-check

1. Why did the fifth ConfigMap fail against a quota of five?
2. What did enforcing `baseline` on the host namespace change for the virtual cluster's tenant?

<details markdown="1"><summary>Answers</summary>

1. `kube-root-ca.crt`, created in every namespace, already counted as one.
2. The privileged pod could no longer be synced to the host; it stayed Pending inside with a SyncError.

</details>

## Sources

- Kubernetes docs: Multi-tenancy. <https://kubernetes.io/docs/concepts/security/multi-tenancy/>; Resource quotas
  (scopes, limit PriorityClass consumption by default). <https://kubernetes.io/docs/concepts/policy/resource-quotas/>;
  Pod priority and preemption. <https://kubernetes.io/docs/concepts/scheduling-eviction/pod-priority-preemption/>
- vCluster docs: What are virtual clusters (shared and private nodes, 0.38 status).
  <https://www.vcluster.com/docs/vcluster/introduction/what-are-virtual-clusters>; Sync configuration.
  <https://www.vcluster.com/docs/vcluster/configure/vcluster-yaml/sync/>
- OpenCost specification (workload cost as max(request, usage), idle and shared costs). <https://opencost.io/docs/specification>
- Handbook lab: `labs/05-kubernetes-internals/run-c24.sh` (kind with Kubernetes 1.37.0, vcluster chart 0.38.0; 2026-12-02).
