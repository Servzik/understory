# Interview bank: Autoscaling

Entries for chapter C22. Answer aloud before opening each block. Tags use the format `track · level · topic`.
Entries are added with each chapter; questions worked inside a chapter's interview section are not repeated
here. Numbers quoted come from the handbook's lab on one kind node (Kubernetes 1.37, metrics-server 0.9.0, KEDA
2.21.1, VPA 1.8.1), so treat them as orders of magnitude.

---

### AS-01 The HPA has been at the same replica count all day although CPU sits at 45% against a 50% target. Bug?

`SRE · fundamental · HPA tolerance`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The tolerance band.

**Strong spoken answer.** No: 45/50 is a ratio of 0.9, at the edge of the default 10% tolerance, and the HPA does not
act within it. In the lab one HPA held four replicas at 50 to 52% and another five at around 41% for the whole steady
phase. If I want tighter tracking, since Kubernetes 1.37 I can set `behavior.scaleUp.tolerance` and
`scaleDown.tolerance` per HPA; the cluster default is a controller-manager flag. Tighter tolerance means more churn.

**Follow-up chain.**

1. *What else freezes replicas?* `ScalingLimited` at min or max, the scale-down window, missing metrics.

**Weak answer and red flags.** "The HPA is broken; restart the controller manager."

**Chapter:** [C22](../03-kubernetes/22-autoscaling.md).

</details>

### AS-02 Traffic doubled at 09:00 but new pods were ready only at 09:04. Where did four minutes go?

`SRE · senior · scaling latency`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The chain of loops.

**Strong spoken answer.** I would timestamp each link: metrics (kubelet and metrics-server windows; in the lab the
first HPA decision came 26 to 31 s after load started), the HPA sync (15 s) and its scale-up policy (100% or 4
pods per 15 s), scheduling (were pods pending?), node provisioning if pending (Cluster Autoscaler scan, VM boot,
join), image pull, then startup and readiness probes. Four minutes usually means nodes or images. Fixes: headroom
through a lower target, over-provisioning pods, pre-pulled or smaller images, faster readiness, scheduled
pre-scaling for known peaks.

**Follow-up chain.**

1. *How do you see it?* Events on the HPA, pod `PodScheduled` and `Ready` condition times, node creation times.

**Weak answer and red flags.** "Lower the sync period" without measuring the chain.

**Chapter:** [C22](../03-kubernetes/22-autoscaling.md).

</details>

### AS-03 After a spike, replicas stayed high for five minutes and the finance team noticed. Explain and fix.

`SRE, FinOps · fundamental · stabilisation`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The scale-down window.

**Strong spoken answer.** The default scale-down stabilisation window is 300 s: the HPA uses the highest
recommendation of the last five minutes, to avoid flapping. In the lab the default HPA returned to one replica
326 to 347 s after the load stopped; an identical HPA with a 30 s window did it in 75 s. I would
shorten the window or add a rate policy for services whose load really drops, and keep a long window where
spikes repeat, since scaling up again costs latency.

**Follow-up chain.**

1. *What does a policy add?* Limits on how many pods or what percentage can be removed per period.

**Weak answer and red flags.** Setting the window to zero everywhere.

**Chapter:** [C22](../03-kubernetes/22-autoscaling.md).

</details>

### AS-04 Design autoscaling for a queue consumer that is idle most of the day.

`Platform · senior · KEDA`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Scale to zero and its costs.

**Strong spoken answer.** KEDA with the queue's scaler: a target number of messages per replica based on what one
replica drains, `minReplicaCount: 0`, an activation threshold, a cooldown before zero, and a max replica count
that the downstream system can take. KEDA activates zero to one itself and creates an HPA for one to N. In the lab
40 jobs got a first worker in about 4 s, peaked at 6 or 7, and went back to zero 26 to 27 s after the queue emptied.
I would alert on message age as well as length, and use `minReplicaCount: 1` if the first message cannot wait for
a cold start.

**Follow-up chain.**

1. *Why did KEDA add workers after the queue was empty?* The HPA acted on a metric sampled seconds earlier; size targets and cooldown with that lag in mind.

**Weak answer and red flags.** CPU-based HPA for a consumer whose CPU does not track the backlog.

**Chapter:** [C22](../03-kubernetes/22-autoscaling.md).

</details>

### AS-05 Can you run HPA and VPA on the same Deployment?

`Platform · senior · HPA and VPA`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Feedback loops that fight.

**Strong spoken answer.** Not both on CPU or memory. HPA utilisation is usage divided by request; VPA changes the
request; so VPA raising requests lowers utilisation and the HPA removes replicas, which raises per-pod usage, and
the loops chase each other. Use VPA for right-sizing (or `Off` mode for recommendations) and HPA on a different
signal such as requests per second or queue depth, or VPA on memory only with HPA on CPU if that suits the service.

**Follow-up chain.**

1. *What else surprised you about VPA?* It keeps the original request-to-limit ratio, so in the lab a 476m request got a 9520m limit, above `maxAllowed`.

**Weak answer and red flags.** "Yes, they complement each other" with no mention of the shared metric.

**Chapter:** [C22](../03-kubernetes/22-autoscaling.md).

</details>

### AS-06 What does in-place pod resize change for vertical scaling?

`Platform · senior · in-place resize`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing it is stable and what still restarts.

**Strong spoken answer.** Since Kubernetes 1.35 (stable) a running pod's CPU and memory can change through the
`resize` subresource, and each resource has a `resizePolicy`. In the lab a CPU limit went from 200m to 600m in
about 0.2 s with no restart and the cgroup's `cpu.max` changed; a memory change declared `RestartContainer`
restarted the container once. A resize the node cannot fit was refused, and changing resources through the main
pod object is still forbidden. VPA's `InPlaceOrRecreate` mode uses it: the lab's VPA resized the pod without
evicting it.

**Follow-up chain.**

1. *Does memory shrink safely in place?* Only if the process gives memory back; a lower limit below usage risks an OOM kill, which is why RestartContainer exists.

**Weak answer and red flags.** "Resources are immutable; you always recreate pods."

**Chapter:** [C22](../03-kubernetes/22-autoscaling.md), [C9](../03-kubernetes/09-resources.md).

</details>

### AS-07 Nodes are mostly idle but the Cluster Autoscaler will not remove them. Why?

`SRE · senior · Cluster Autoscaler`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Scale-down conditions.

**Strong spoken answer.** The FAQ's conditions: requests (not usage) on the node must be under 50% of allocatable by
default, every pod must be movable, and the node must have been unneeded for 10 minutes. Common blockers: PDBs
that allow no disruption, pods without a controller, pods with local storage, kube-system pods without a PDB,
`cluster-autoscaler.kubernetes.io/safe-to-evict: "false"`, and node scale-down disabled by annotation. I would
read the autoscaler's status and events for the node, then fix requests that are inflated, since the 50% rule
reads requests.

**Follow-up chain.**

1. *What is Karpenter's equivalent?* Consolidation, blocked by PDBs and `karpenter.sh/do-not-disrupt`, rate-limited by NodePool budgets (10% by default).

**Weak answer and red flags.** "Usage is low, so it should scale down."

**Chapter:** [C22](../03-kubernetes/22-autoscaling.md).

</details>

### AS-08 When would you choose Cluster Autoscaler over Karpenter?

`Platform · senior · node autoscaling`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Trade-offs, not fashion.

**Strong spoken answer.** Cluster Autoscaler resizes pre-defined node groups; Karpenter picks machines per pending
pods from NodePool constraints and also manages lifecycle (consolidation, drift, expiry). I keep Cluster Autoscaler
for a few homogeneous groups, for a provider without a mature Karpenter integration, or where node groups are the
unit of change and audit. Karpenter wins with many shapes, spot and on-demand mixes, GPUs, and when I want nodes
replaced on drift. Either way, disruption controls (PDBs, budgets) matter more than the choice.

**Follow-up chain.**

1. *What changes with a managed mode?* With EKS Auto Mode, AWS runs the node autoscaling (Karpenter underneath), and you configure NodePools rather than the controller.

**Weak answer and red flags.** "Karpenter is always better."

**Chapter:** [C22](../03-kubernetes/22-autoscaling.md), [D5](../04-cloud/05-eks.md).

</details>

### AS-09 Your HPA uses CPU, but latency rises before CPU does. What do you scale on instead?

`SRE · senior · custom metrics`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Choosing the signal.

**Strong spoken answer.** Something closer to demand: requests per second per pod, in-flight requests or queue
depth, through the custom or external metrics API (Prometheus adapter, KEDA's Prometheus scaler). CPU lags for
I/O-bound services and for runtimes with warm-up. I keep CPU as a second metric (the HPA takes the highest
recommendation across metrics), set the target from a load test (the RPS one pod handles within its SLO), and
alert when the HPA is at max.

**Follow-up chain.**

1. *Why not scale on latency directly?* Latency also rises for reasons more replicas do not fix (a slow dependency), and it is a lagging, noisy signal.

**Weak answer and red flags.** Lowering the CPU target until it "works".

**Chapter:** [C22](../03-kubernetes/22-autoscaling.md), [G12](../07-observability-sre/12-capacity-load-testing.md).

</details>

### AS-10 What are over-provisioning pods?

`Platform · senior · headroom`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Buying time against node provisioning.

**Strong spoken answer.** Placeholder pods with requests and a negative-priority PriorityClass. They keep spare nodes
running; when real pods arrive they preempt the placeholders, which go pending and make the node autoscaler add a
node in the background. The real pods start in seconds instead of waiting for a VM. The cost is the idle capacity,
so size it to the spike you need to absorb before new nodes arrive.

**Follow-up chain.**

1. *How much?* Enough for the scale-up the HPA makes during one node boot time.

**Weak answer and red flags.** "Just set minReplicas higher everywhere."

**Chapter:** [C22](../03-kubernetes/22-autoscaling.md), [C6](../03-kubernetes/06-scheduler.md).

</details>
