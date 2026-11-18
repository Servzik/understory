# C6 Scheduler

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-18
**Prerequisites:** [C4](04-api-server.md) (the scheduler is an API client that watches and binds),
[A2](../01-foundations/02-cpu-scheduling.md) (CPU requests become cgroup weights).

**Progress**

- [ ] I can describe the scheduling cycle: queue, filter, score, reserve, permit, bind
- [ ] I can read a FailedScheduling message and say why a pod is Pending
- [ ] I can explain affinity, taints, topology spread, priority and preemption, and their traps
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

"Why is my pod Pending?" is one of the most common questions on any Kubernetes platform, and the answers
are scheduler mechanics: requests that do not fit allocatable capacity, a taint, a hard affinity rule, a
spread constraint that counts a zone nobody can use. Preemption silently evicts lower-priority work,
NoExecute taints evict pods after a node fails, and spread constraints never move pods that already
run. Interviewers use the scheduler to test whether you can reason about placement rather than guess.

## Mental model

The scheduler is a controller with one job: for each pod with no `spec.nodeName`, pick a node and write
a **binding**. It works on its own cached view of nodes and pods, one pod at a time:

```text
queue: PreEnqueue (scheduling gates) ─▶ activeQ (ordered by QueueSort: priority) ─ backoffQ ─ unschedulable pool
  │  pop the highest-priority pod
  ▼
scheduling cycle:  PreFilter ─▶ Filter (nodes: fits? taints? affinity? spread?) ─▶ none fit? PostFilter = preemption
                   PreScore ─▶ Score ─▶ NormalizeScore ─▶ pick the best ─▶ Reserve ─▶ Permit
  ▼
binding cycle (asynchronous):  WaitOnPermit ─▶ PreBind (e.g. bind PVCs, allocate DRA claims) ─▶ Bind (POST pods/binding) ─▶ PostBind
```

**Filters** are hard rules: requests against allocatable, the node's pod limit, taints, required
affinity, spread with `DoNotSchedule`, volumes and host ports. **Scores** are preferences: preferred
affinity, spread with `ScheduleAnyway`, resource allocation (`LeastAllocated` by default, which spreads
load; `MostAllocated` bin-packs, which suits autoscaled clusters), image locality. A pod no node passes stays **Pending**, and the
scheduler records each node's reason in a `FailedScheduling` event; it retries when something in the
cluster changes that could help. Once bound, a pod is never moved by the scheduler.

The lab uses a kind cluster (Kubernetes 1.37.0) with three workers in three zones, each reserving 30 of
its 32 CPUs so that 2 CPUs are allocatable, and reads the scheduler's decisions from events and from its
own metrics. All outputs are from the tested run.

## How it actually works

### Requests, allocatable and "Insufficient cpu"

The scheduler compares the sum of **requests** on a node, not actual usage, with the node's
**allocatable** resources: capacity minus `kubeReserved`, `systemReserved` and the eviction threshold.

```text
NODE               ZONE     CPU   ALLOCATABLE_CPU   ALLOCATABLE_MEM   TAINT
c6-control-plane   <none>   32    2                 1541308Ki         node-role.kubernetes.io/control-plane
c6-worker          zone-a   32    2                 1541308Ki         <none>
c6-worker2         zone-b   32    2                 1541308Ki         <none>
c6-worker3         zone-c   32    2                 1541308Ki         <none>
already requested on c6-worker:  cpu 100m (5%) 0 (0%)
```

A pod requesting 2,500 millicores cannot fit anywhere:

```text
pod big (requests 2500m CPU): Pending, condition Unschedulable
FailedScheduling: 0/4 nodes are available: 1 node(s) had untolerated taint(s), 3 Insufficient cpu. preemption: 0/4 nodes are available: 4 Preemption is not helpful for scheduling.
scheduler_pending_pods{queue="unschedulable"} 1
scheduler_unschedulable_pods{plugin="NodeResourcesFit",profile="default-scheduler"} 1
scheduler_unschedulable_pods{plugin="TaintToleration",profile="default-scheduler"} 1
```

The message is the answer to "why is my pod Pending": it counts nodes under the first filter each
failed (so fixing one reason can reveal another), here three
workers without enough CPU and the control plane with a taint, then says whether preemption could help.
Preemption is "not helpful" because even an empty worker has only 2 CPUs. The scheduler's metrics show
the pod in its **unschedulable** queue and attribute it to the `NodeResourcesFit` and `TaintToleration`
plugins. A node that is 5% busy by requests can be 100% busy by usage, and the reverse: pods without
requests pass the resource filter as if they cost nothing (scoring counts them as 100m CPU and 200 MB),
which is how nodes get overcommitted.

The request the scheduler uses for a pod is the larger of its biggest init container and the sum of its
app containers (plus restartable sidecar init containers), plus any RuntimeClass pod overhead. If a
container sets only limits, its requests default to the limits. Extended resources (GPUs, for example)
are whole numbers and are never overcommitted.

### Node affinity: required versus preferred

```text
required-zone-d: Pending
preferred-zone-d: Running c6-worker2
preferred-zone-b: Running c6-worker2
required-zone-d: 0/4 nodes are available: 1 node(s) had untolerated taint(s), 3 node(s) didn't match Pod's node affinity/selector. ...
```

`requiredDuringSchedulingIgnoredDuringExecution` is a filter: no node in `zone-d` exists, so the pod
waits forever. `preferredDuringSchedulingIgnoredDuringExecution` is a score: with no match the pod
still runs somewhere, and with a possible match (zone-b) it lands there here, though other
scoring plugins could in principle outweigh it. "IgnoredDuringExecution" means
that changing a node's labels later does not evict pods that no longer match. `nodeSelector` is the
simple, required form.

### Taints and tolerations

A **taint** on a node repels pods that do not **tolerate** it. Effects: `NoSchedule` (filter),
`PreferNoSchedule` (score) and `NoExecute`, which also evicts running pods that do not tolerate it, after
their `tolerationSeconds` if they set one:

```text
plain: marked for deletion 0 s after the taint
tolerates-10s: marked for deletion 10 s after the taint
still running: tolerates-forever
```

The eviction is done by the `taint-eviction-controller` in the controller manager, not by the
scheduler. This is how node failures turn into pod rescheduling: when a node stops renewing its Lease
for `--node-monitor-grace-period` (50 s by default), the node lifecycle controller adds
`node.kubernetes.io/unreachable` or `not-ready` taints with effect `NoExecute`, and the
`DefaultTolerationSeconds` admission plugin gives pods that do not already tolerate them a 300-second
toleration, so pods on a dead node are deleted roughly 50 + 300 seconds after it stopped. DaemonSet pods
tolerate these taints indefinitely. When many nodes in a zone fail at once, the controller slows or
stops evictions (`--node-eviction-rate`, `--secondary-node-eviction-rate`,
`--unhealthy-zone-threshold`), so a network partition does not empty a zone.
A toleration only allows a pod onto a tainted node; it does not attract it there, so dedicated nodes
need a taint and node affinity.

### Topology spread constraints

`topologySpreadConstraints` keep the difference (**skew**) between the most and least loaded domain,
here zones, at most `maxSkew` for pods matching a label selector. The lab tainted zone-c's node
`NoSchedule` and created three six-replica Deployments:

```text
zone-c tainted NoSchedule:
  strict: zone-a=1 zone-b=1 zone-c=0 pending=4
  honor: zone-a=3 zone-b=3 zone-c=0 pending=0
  soft: zone-a=3 zone-b=3 zone-c=0 pending=0
  a Pending strict pod: 0/4 nodes are available: 2 node(s) didn't match pod topology spread constraints, 2 node(s) had untolerated taint(s). ...
taint removed:
  strict: zone-a=2 zone-b=2 zone-c=2 pending=0
  honor: zone-a=3 zone-b=3 zone-c=0 pending=0
  soft: zone-a=3 zone-b=3 zone-c=0 pending=0
after a plain rollout restart (no matchLabelKeys):
  honor: zone-a=0 zone-b=3 zone-c=3 pending=0
  soft: zone-a=3 zone-b=0 zone-c=3 pending=0
honor after a second rollout, with matchLabelKeys [pod-template-hash]: zone-a=2 zone-b=2 zone-c=2 pending=0
```

- **strict** (`whenUnsatisfiable: DoNotSchedule`, defaults) counted zone-c as a domain with zero pods
  even though nothing could be scheduled there (`nodeTaintsPolicy` defaults to `Ignore`), so a third pod
  in zone-a or zone-b would have made the skew 2: four of six replicas stayed Pending.
- **honor** (`nodeTaintsPolicy: Honor`) left the tainted node out of the calculation and ran 3/3/0.
- **soft** (`ScheduleAnyway`) treats the skew as a scoring preference and ran 3/3/0.

When zone-c came back, only the Pending pods used it. The running pods of `honor` and `soft` never
moved: the scheduler places pods once and never rebalances; that is the job of the **descheduler** or of
new pods. A plain rollout did create new pods, but with a trap: old and new ReplicaSets share the
`app` label, so each new pod was spread against the old ones, which pulled the first new pods into the
empty zone; once the old pods were gone, the new ReplicaSet was left at 0/3/3 and 3/0/3. With
`matchLabelKeys: [pod-template-hash]` the constraint counts only pods of the same ReplicaSet, and the
next rollout came out 2/2/2. (Since 1.34 the API server merges those keys into the label selector when
the pod is created.) `minDomains` handles the case of too few domains: when fewer eligible domains
exist than `minDomains`, the global minimum counts as 0, so each existing domain takes at most
`maxSkew` pods and the rest wait (for example until a cluster autoscaler adds a zone). Pods that set no
constraints but belong to a Service, ReplicaSet, StatefulSet or ReplicationController get the
scheduler's built-in soft defaults: `maxSkew` 3 per node and 5 per zone, `ScheduleAnyway`.

### Pod affinity and anti-affinity

Inter-pod rules place pods relative to other pods in a topology domain:

```text
anti: zone-a=1 zone-b=1 zone-c=1 pending=1
Pending pod: 0/4 nodes are available: 1 node(s) had untolerated taint(s), 3 node(s) didn't match pod anti-affinity rules. ...
```

Required anti-affinity on `kubernetes.io/hostname` caps replicas at one per node: the fourth replica
waits until a fourth node exists (an autoscaler would add one, since a new node would fit it). That makes required anti-affinity a capacity decision, and in large
clusters inter-pod affinity is also one of the more expensive filters. For "spread my replicas", topology
spread or preferred anti-affinity is usually the better tool.

### Priority and preemption

A **PriorityClass** gives pods a priority. The queue orders pods by it, and when a pod fits nowhere the
**preemption** step (PostFilter) looks for a node where evicting lower-priority pods would make room:

```text
batch (priority 100, 1500m each): zone-a=1 zone-b=1 zone-c=1 pending=0; PDB allowed disruptions: 0
polite (priority 1000, preemptionPolicy Never): Pending; preemption: not eligible due to preemptionPolicy=Never.
urgent (priority 1000): Running on c6-worker
urgent's events: preemption: found a potential placement for pod on node c6-worker, preempting 1 victims
Preempted: batch-7b4c57f66f-dn78r: Preempted by pod 9bc7e2e1-d0a8-4a94-8b70-11d1bb9c8e25 on node c6-worker
batch now: zone-a=0 zone-b=1 zone-c=1 pending=1; polite: Pending
scheduler_preemption_attempts_total 17
scheduler_preemption_victims_sum 1
scheduler_preemption_victims_count 1
```

The scheduler chose one node and one victim. On each candidate node it removes all lower-priority pods
in a simulation, then adds back as many as still fit, PDB-protected ones first; what cannot be added back
are the victims. Among candidate nodes it prefers, in order, the fewest PDB violations, the lowest
priority of the most important victim, the lowest sum of victim priorities, the fewest victims, and the
victims that started most recently. PDBs are respected
only on a best-effort basis: here the budget allowed zero disruptions and a pod was evicted anyway.
The victim gets its normal graceful termination, and the preemptor waits with `nominatedNodeName` until
the space is free. A pod with `preemptionPolicy: Never` keeps its place in the queue by priority but never
evicts anyone, which suits batch work that should jump the queue but not disturb running pods; `polite`
stayed Pending. The Pending batch pod is the ReplicaSet's replacement for the victim, which has nothing
of lower priority left to preempt. Built-in classes
`system-cluster-critical` and `system-node-critical` (priorities of about two billion) protect cluster
components.

### Queueing, retries and scale

A pod that does not fit is not retried in a loop. It waits in the unschedulable pool until a cluster
event that its failing plugins say could help (a node added, a pod deleted, a label changed; these
**QueueingHints** are stable since 1.34) moves it back, with a back-off of 1 to 10 seconds for repeated
failures, and a periodic flush after five minutes as a safety net. The counters are cumulative
attempts since the scheduler started, kube-system pods included:

```text
scheduler_schedule_attempts_total{profile="default-scheduler",result="scheduled"} 59
scheduler_schedule_attempts_total{profile="default-scheduler",result="unschedulable"} 17
```

**Scheduling gates** (`spec.schedulingGates`, GA in 1.30) stop a pod at PreEnqueue until a controller
removes them; such pods are reported as `scheduler_pending_pods{queue="gated"}`. In large clusters the
scheduler stops filtering once it has found enough feasible nodes (`percentageOfNodesToScore`: adaptive
by default, 50% of nodes at 100 nodes falling to 10% at 5,000 with a 5% floor, and never fewer than 100
nodes) and scores only those, to keep throughput up. **Gang scheduling** (all pods of a job or none) is
not in the default scheduler's enabled set: Kubernetes 1.37 has a beta `GangScheduling` plugin with a
Workload API behind a feature gate that is off by default; in practice Kueue, Volcano or the
coscheduling plugin provide it. Several **profiles** or entirely separate schedulers can run side by side, selected per
pod with `schedulerName`.

## Hands-on

```bash
bash labs/05-kubernetes-internals/run-c6.sh                  # about 5 minutes; a four-node kind cluster
KEEP_CLUSTER=1 bash labs/05-kubernetes-internals/run-c6.sh   # keep cluster c6 to explore
```

Commands to know:

```bash
kubectl describe pod POD | sed -n '/Events/,$p'                 # FailedScheduling: the reason per node
kubectl get events -A --field-selector reason=FailedScheduling
kubectl describe node NODE | sed -n '/Allocated resources/,/Events/p'   # requests against allocatable
kubectl get pod POD -o jsonpath='{.status.nominatedNodeName}'  # waiting for preemption victims
kubectl get events -A --field-selector reason=Preempted
kubectl taint node NODE key=value:NoSchedule; kubectl taint node NODE key-
kubectl get priorityclasses
```

Break-it exercises (predict first; the [lab page](../labs/kubernetes-internals.md) lists the files):

1. Give `strict` a `minDomains: 3` while zone-c is tainted. What changes?
2. Add `whenUnsatisfiable: DoNotSchedule` spread on hostname with `maxSkew: 1` to a 7-replica Deployment.
   Where do the replicas go?
3. Create a second high-priority pod while `urgent` runs. Which pod is preempted, and why that one?
4. Remove all requests from `batch` and create `urgent` again. Is anything preempted?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Pending, `Insufficient cpu/memory` | Requests exceed free allocatable on every node | FailedScheduling counts; node "Allocated resources" | Right-size requests; add nodes (an autoscaler adds them if a new node would fit the pod) |
| Pending, no FailedScheduling event | Scheduling gates, another `schedulerName`, or the event expired (about an hour) | `spec.schedulingGates`; the `PodScheduled` condition's message | Remove the gate; check the scheduler; read the condition |
| Pending, `didn't match Pod's node affinity/selector` | Required affinity or `nodeSelector` matches no node | The pod's affinity and node labels | Fix labels or the rule; use preferred where it is a preference |
| Pending, `untolerated taint` | Nodes tainted, pod lacks the toleration | `kubectl describe node` taints | Add the toleration, or untaint |
| Some replicas Pending in a healthy cluster | Strict topology spread counting an unusable domain, or required anti-affinity with too few nodes | `didn't match pod topology spread constraints` / `anti-affinity rules` | `nodeTaintsPolicy: Honor`, `ScheduleAnyway`, more nodes |
| Zones unbalanced after an outage | The scheduler never moves running pods | Pods per zone | Descheduler, or a rollout with `matchLabelKeys` |
| Batch pods disappear, `Preempted` events | Higher-priority pods preempted them, PDB or not | `Preempted` events, `nominatedNodeName` | Priorities by design; `preemptionPolicy: Never` for queue-jumpers that must not evict |
| Pods evicted about 6 minutes after a node failure | 50 s grace period, then `NoExecute` unreachable/not-ready taints with a 300 s default toleration | `TaintManagerEviction` events | Set `tolerationSeconds` per workload: shorter for stateless, longer for stateful |
| Node full by usage but not by requests | Pods without requests, or requests far below use | Metrics versus requests | Requests from measured usage; LimitRange defaults |

## Trade-offs and alternatives

- **Required or preferred rules.** Required rules are guarantees that can leave pods Pending forever;
  preferred rules degrade gracefully. Default: preferred unless violating the rule is worse than not
  running.
- **Topology spread or anti-affinity.** Spread allows several pods per domain with a bounded skew and
  scales better; required anti-affinity is strict one-per-domain. Default: spread with `maxSkew: 1`,
  `nodeTaintsPolicy: Honor` and `matchLabelKeys: [pod-template-hash]`.
- **DoNotSchedule or ScheduleAnyway.** Hard availability guarantee versus never blocking. Default: hard on
  zones for services that must survive a zone loss, soft on hosts.
- **Priorities.** A few well-defined classes (critical services, normal, batch) beat many; preemption
  means low-priority work must tolerate being killed.
- **Descheduler.** Rebalances by evicting, which costs restarts; run it with conservative policies.

## Production concerns

- **Requests are the scheduler's only view of CPU and memory load**: set them from measured usage, and
  use LimitRange defaults so nothing is scheduled as free. (It also enforces the node's pod limit,
  volume attach limits and host ports.)
- **Pending pods drive autoscaling**: the cluster autoscaler simulates its node groups' template nodes
  and adds one when the Pending pod would fit there, whatever the reason (resources, affinity, taints,
  spread); Karpenter provisions nodes shaped by the pod's constraints. Pods no node shape can satisfy,
  and pods below the cluster autoscaler's expendable priority cutoff (default -10), do not trigger
  scale-up.
- **Zone spread for availability** needs spread constraints and enough capacity in every zone, or a
  zone outage leaves replicas Pending.
- **Node failure timing**: the default 300 s tolerations decide how fast pods leave a dead node.
- **Scheduler health**: `scheduler_pending_pods`, `scheduler_schedule_attempts_total` by result and
  scheduling latency metrics belong on the control-plane dashboard.

## Common misconceptions

- **"The scheduler looks at real CPU usage."** It only sums requests against allocatable.
- **"A toleration makes pods go to the tainted node."** It only permits it; affinity attracts.
- **"Topology spread keeps pods balanced."** Only at scheduling time; it never moves running pods.
- **"PodDisruptionBudgets prevent preemption."** Preemption respects them only on a best-effort basis.
- **"Pending means the cluster is full."** It means no node passed every filter; read the reasons.

## Interview section

### Say it out loud (about 60 seconds)

> The scheduler watches for pods without a node, takes them one at a time by priority, filters nodes on
> hard rules (requests against allocatable, taints, required affinity, strict spread), scores the rest
> on preferences, reserves and binds. If nothing fits, preemption looks for lower-priority pods to evict;
> otherwise the pod stays Pending and a FailedScheduling event counts each node's reason, like "3
> Insufficient cpu, 1 untolerated taint". It only uses requests, not usage, and never moves a running pod:
> in a lab, pods spread 3/3/0 while a zone was tainted stayed that way after it recovered, and a strict
> spread that still counted the tainted zone left four of six replicas Pending. Preemption ignored a PDB
> that allowed zero disruptions. NoExecute taints evict, which is how pods leave a dead node after the
> default 300 seconds.

### Fundamental

**Q1. A pod is Pending. How do you find out why?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** reading the scheduler's output.

**Strong answer.** `kubectl describe pod` and its `FailedScheduling` event: the message counts nodes per
failing reason, for example "0/4 nodes are available: 1 node(s) had untolerated taint(s), 3 Insufficient
cpu", and says whether preemption could help. Then check the matching thing: node allocatable and
already-requested resources for "Insufficient", the pod's affinity and node labels for "didn't match",
node taints, spread constraints, PVC binding and ports. If there is no FailedScheduling event at all,
the pod may have scheduling gates or name another scheduler, or the event has expired (events live
about an hour), in which case the `PodScheduled` condition still carries the message. A ResourceQuota
problem looks different: the pod is rejected at admission and never exists, so the error is a
`FailedCreate` event on its ReplicaSet. In a lab, a 2,500 m request on nodes with 2 CPUs allocatable
gave exactly that message, and the scheduler's metrics put the pod in its unschedulable queue under the
`NodeResourcesFit` and `TaintToleration` plugins.

**Follow-ups.** *Would adding nodes help?* When a new node of some available shape would fit the pod;
the cluster autoscaler simulates exactly that, and ignores pods no node group could satisfy. *Why "Preemption is not helpful"?* Even evicting
everything evictable would not make room.

**Weak answer:** "Restart the scheduler."

</details>

**Q2. What is the difference between `requiredDuringScheduling` and `preferredDuringScheduling`?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** filters versus scores.

**Strong answer.** Required rules are filters: a node that does not match is excluded, and if none matches
the pod stays Pending. Preferred rules are weighted scores: matching nodes rank higher, but the pod runs
elsewhere if none matches. In a lab, a required rule for a zone that did not exist left the pod Pending
with "didn't match Pod's node affinity/selector"; the same rule as a preference scheduled immediately,
and a preference that could match landed in that zone. "IgnoredDuringExecution" in both names means
that later label changes do not evict running pods.

**Follow-ups.** *When is required right?* Hardware or licensing constraints, data residency.
*What about taints?* A taint is the node saying no; a toleration lifts it; affinity attracts.

**Weak answer:** "Required is stronger, preferred is weaker."

</details>

### Senior

**Q3. Why does topology spread not rebalance, and how do you get balance back?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** scheduling as a one-time decision.

**Strong answer.** Spread constraints are evaluated only when a pod is scheduled. After a zone outage or
maintenance, running pods stay where they are. In a lab, six replicas ran 3/3/0 while one zone was
tainted, and after the taint was removed they stayed 3/3/0; only pods that were still Pending went to the
recovered zone. To restore balance: a rollout, but with `matchLabelKeys: [pod-template-hash]`, so the
new ReplicaSet is spread on its own; in the lab a plain rollout left the new pods at 0/3/3 because they
were spread against the old ones, and the rollout with `matchLabelKeys` gave 2/2/2. Or the descheduler,
which evicts pods that violate constraints so they are rescheduled. Also beware the opposite trap: with the default
`nodeTaintsPolicy: Ignore`, a strict constraint counts tainted nodes, and in the lab four of six replicas
stayed Pending because the empty, tainted zone pinned the skew.

**Follow-ups.** *What does `minDomains` do?* With fewer eligible domains than `minDomains`, the minimum
counts as 0, so each domain takes at most `maxSkew` pods and the rest wait for more domains. *Does `ScheduleAnyway` guarantee anything?* No, it is a score.

**Weak answer:** "The scheduler rebalances periodically."

</details>

**Q4. How does preemption choose its victims, and can a PodDisruptionBudget stop it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** preemption internals.

**Strong answer.** When a pod fits nowhere, the preemption plugin simulates, node by node, removing all
lower-priority pods and adding back as many as still fit (PDB-protected ones first); the rest are that
node's victims. It prefers nodes with the fewest PDB violations, then the lowest priority of the most
important victim, then the lowest sum of victim priorities, then the fewest victims, then the most
recently started victims; the preemptor waits with `nominatedNodeName`.
PDBs are only best effort: in a lab, a high-priority pod preempted a replica whose PDB allowed zero
disruptions. Equal and higher priorities are never victims, and a pod with `preemptionPolicy: Never`
waits instead of evicting; in the same lab such a pod stayed Pending.

**Follow-ups.** *Why might the preemptor end up on another node?* If another node frees up first, the
scheduler can bind it there. *How do you protect critical system pods?* The `system-*-critical` classes.

**Weak answer:** "It kills random pods", or "PDBs prevent it."

</details>

### Staff

**Q5. Design scheduling policy for a shared cluster running critical services and batch jobs.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** turning mechanisms into a platform policy.

**Strong answer.** Define a few PriorityClasses: system classes for cluster components, a high class for
user-facing services, a default, and a low batch class; give batch jobs a queue-jumping class with
`preemptionPolicy: Never` if they must not evict. Make requests mandatory and realistic (LimitRange
defaults, VPA recommendations), because the scheduler only sees requests. Spread services across zones
with topology spread (`maxSkew: 1`, `DoNotSchedule` on zones with `nodeTaintsPolicy: Honor`,
`matchLabelKeys` for rollouts) and keep enough headroom per zone to absorb a zone loss. Isolate special
hardware with taints plus affinity. Batch can run on preemptible capacity, with checkpointing because
preemption can override PDBs, and a queueing system (Kueue) with scheduling gates for quotas. Run the
descheduler conservatively to restore balance after incidents, and watch Pending pods by reason so you
know whether you need capacity or fixed rules.

**Follow-ups.** *Why not give everything high priority?* Then nothing can preempt and priority means
nothing. *What about GPUs?* Taints, extended resources or dynamic resource allocation, and gang scheduling
for jobs that need all workers at once (Kueue, Volcano or the coscheduling plugin; the in-tree
`GangScheduling` plugin is beta and off by default in 1.37).

**Weak answer:** "Use node selectors for everything."

</details>

More entries: [interview bank, Kubernetes internals](../interview-bank/kubernetes-internals.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Cycle | PreEnqueue, QueueSort → PreFilter → Filter → (PostFilter = preemption) → PreScore → Score → NormalizeScore → Reserve → Permit → async: WaitOnPermit, PreBind, Bind, PostBind |
| Resource fit | sum of requests ≤ allocatable (capacity − reserved − eviction threshold); usage is ignored |
| Pending (measured) | "0/4 nodes are available: 1 untolerated taint, 3 Insufficient cpu"; metric by plugin |
| Affinity (measured) | required + no match = Pending; preferred + no match = runs anyway |
| NoExecute (measured) | no toleration: evicted at once; `tolerationSeconds: 10`: 10 s; node failure: 50 s grace + 300 s toleration |
| Spread (measured) | strict with a tainted zone (taints ignored by default): 1/1/0 + 4 Pending; Honor: 3/3/0; no rebalance; plain rollout 0/3/3, with `matchLabelKeys` 2/2/2 |
| Anti-affinity (measured) | required per hostname, 4 replicas, 3 nodes: 1 Pending |
| Preemption (measured) | 1 victim despite a PDB allowing 0; `preemptionPolicy: Never` waits |
| Metrics | `scheduler_pending_pods{queue}`, `scheduler_unschedulable_pods{plugin}`, `scheduler_schedule_attempts_total{result}` |

## Self-check

<details markdown="1"><summary>1. Why did the scheduler say "Insufficient cpu" on 32-CPU nodes?</summary>

It compares requests with allocatable, which was 2 CPUs after the 30-CPU reservation.

</details>

<details markdown="1"><summary>2. Why did the preferred rule for a missing zone still schedule?</summary>

Preferred rules are scores, not filters; with no matching node, every node scores the same for that rule.

</details>

<details markdown="1"><summary>3. Why did the strict spread leave four replicas Pending?</summary>

With `nodeTaintsPolicy: Ignore` the tainted zone still counted as a domain with zero pods, so any third
pod in zone-a or zone-b would have made the skew 2.

</details>

<details markdown="1"><summary>4. Why did the honor and soft Deployments stay 3/3/0 after the taint was removed?</summary>

The scheduler places each pod once; nothing moves running pods.

</details>

<details markdown="1"><summary>5. Why was a pod preempted although its PDB allowed no disruptions?</summary>

Preemption tries to respect PDBs but violates them when there is no other choice.

</details>

<details markdown="1"><summary>6. Why did a plain rollout leave the new pods at 0/3/3?</summary>

Old and new pods share the `app` label, so each new pod was spread against the old ones (pulling it to
the empty zone); once the old ones were deleted, the new ReplicaSet's own spread was skewed.
`matchLabelKeys: [pod-template-hash]` fixes that.

</details>

## Sources

- Kubernetes documentation: scheduling framework; kube-scheduler. <https://kubernetes.io/docs/concepts/scheduling-eviction/scheduling-framework/>, <https://kubernetes.io/docs/concepts/scheduling-eviction/kube-scheduler/>
- Kubernetes documentation: assigning pods to nodes (affinity). <https://kubernetes.io/docs/concepts/scheduling-eviction/assign-pod-node/>
- Kubernetes documentation: taints and tolerations; taint-based evictions. <https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/>
- Kubernetes documentation: pod topology spread constraints. <https://kubernetes.io/docs/concepts/scheduling-eviction/topology-spread-constraints/>
- Kubernetes documentation: pod priority and preemption. <https://kubernetes.io/docs/concepts/scheduling-eviction/pod-priority-preemption/>
- Kubernetes documentation: pod scheduling readiness (scheduling gates); scheduler performance tuning. <https://kubernetes.io/docs/concepts/scheduling-eviction/pod-scheduling-readiness/>, <https://kubernetes.io/docs/concepts/scheduling-eviction/scheduler-perf-tuning/>
- Kubernetes descheduler. <https://github.com/kubernetes-sigs/descheduler>
