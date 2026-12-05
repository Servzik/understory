# Interview bank: batch scheduling

Entries for Part H's batch scheduling chapters (H11, H12): Kueue, queues and quotas, gang admission, and choosing a
batch system. Answer aloud before opening each block. Tags use the format `track · level · topic`. Questions worked
inside a chapter's interview section are not repeated here.

Numbers marked measured come from the handbook's lab (`labs/17-kueue`): Kueue v0.21.0 on kind v1.37 with KWOK GPU
nodes.

---

### BS-01 Why isn't the default Kubernetes scheduler enough for a shared GPU cluster?

`Platform, ML platform · fundamental · queueing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The gap between placing pods and admitting jobs.

**Strong spoken answer.** The scheduler places pods one at a time as they appear; it never asks whether a job should
start. Three problems follow. Distributed jobs half-start and can deadlock each other (H6 measured 4 of 8 workers
each). There's no notion of a team's share, so whoever submits first takes the GPUs. And there's no queue with
priorities and policies for who waits. A queueing layer such as Kueue admits whole jobs against quotas, lends idle
quota and takes it back, and leaves placement to the scheduler.

**Follow-up chain.**

1. *Couldn't ResourceQuota do it?* ResourceQuota rejects pods at creation and has no queue, no borrowing and no
   whole-job admission.

**Weak answer and red flags.** "The scheduler is too slow."

**Chapter:** [H11](../08-ai-gpu-infra/11-kueue.md).

</details>

---

### BS-02 Walk me through what happens when a Job is submitted to Kueue.

`Platform · senior · Kueue`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The admission path end to end.

**Strong spoken answer.** The Job carries the label `kueue.x-k8s.io/queue-name`, and Kueue's webhook creates it
suspended, so no pods exist yet. Kueue creates a Workload with the Job's pod sets and requests. The LocalQueue maps it
to a ClusterQueue. Kueue tries the flavors in order: fit in nominal quota, borrow from the cohort, or preempt by
policy. Once quota is reserved and any admission checks pass, Kueue sets the flavor's node labels and tolerations on
the pod template and unsuspends the Job. The Job controller creates pods, and kube-scheduler places them. In my lab
that took about 0.8 seconds, and the pods carried the flavor's node selector.

**Follow-up chain.**

1. *Where do you look when a Job doesn't start?* The Workload's `QuotaReserved` condition, for example
   `insufficient unused quota for nvidia.com/gpu ... N more needed`.

**Weak answer and red flags.** "Kueue schedules the pods onto nodes."

**Chapter:** [H11](../08-ai-gpu-infra/11-kueue.md).

</details>

---

### BS-03 How do borrowing and reclaim work in Kueue?

`Platform · senior · cohorts`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Cohort semantics and their cost.

**Strong spoken answer.** ClusterQueues in a cohort can use each other's unused nominal quota, bounded by the
borrower's `borrowingLimit` and the lender's `lendingLimit`. When the lender later needs its quota for a workload that
fits its nominal quota, and its `reclaimWithinCohort` policy allows it, Kueue preempts workloads from borrowing
queues. They get `Evicted` and `Preempted` conditions with reason `InCohortReclamation`, are suspended and requeued.
In my lab one team borrowed the other's 8 GPUs, and the reclaim took effect in under 2 seconds once the lender
submitted work. The borrower's other job, within its own quota, kept running.

**Follow-up chain.**

1. *How do you make borrowing safe for users?* Borrow only with preemptible, checkpointed jobs; cap with
   `borrowingLimit`; consider fair sharing.

**Weak answer and red flags.** "Borrowed quota is permanent until the job ends."

**Chapter:** [H11](../08-ai-gpu-infra/11-kueue.md).

</details>

---

### BS-04 Does Kueue prevent the gang-scheduling deadlock?

`ML platform · senior · gangs`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Quota-level gangs versus placement.

**Strong spoken answer.** Mostly, at the quota level: a Job is admitted with its whole quota or not at all, so two
whole-cluster jobs don't half-start. In my lab one ran with all its pods and the other stayed suspended with zero
pods. But Kueue admits against quota, not capacity. If quota exceeds what the scheduler can place, because of
cordoned nodes, wrong labels or fragmentation, an admitted job can still half-start. `waitForPodsReady` evicts and
requeues it after a timeout; mine went after 40 seconds. A ProvisioningRequest admission check gets the capacity
before admitting.

**Follow-up chain.**

1. *And true placement gangs?* Native PodGroups (Kubernetes v1.37 beta) or a gang-aware scheduler such as Volcano.

**Weak answer and red flags.** "Yes, completely."

**Chapter:** [H11](../08-ai-gpu-infra/11-kueue.md).

</details>

---

### BS-05 How does Kueue work with the cluster autoscaler?

`Platform · senior · autoscaling`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Separation of concerns between admission and capacity.

**Strong spoken answer.** Kueue doesn't create nodes. Without help, an admitted job's pods go Pending and trigger
normal scale-up pod by pod, which can leave a job half-placed. With a ProvisioningRequest admission check, Kueue
reserves quota, then asks the cluster autoscaler to provision capacity for the whole workload, and admits only when
the request succeeds. That keeps quota and real capacity aligned for elastic GPU pools.

**Follow-up chain.**

1. *And scale-down?* Bin-packed pools and short-lived jobs let whole nodes empty (H6).

**Weak answer and red flags.** "Kueue scales the cluster."

**Chapter:** [H11](../08-ai-gpu-infra/11-kueue.md).

</details>

---

### BS-06 What preemption policies does a Kueue ClusterQueue have?

`Platform · senior · preemption`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing the knobs and their defaults.

**Strong spoken answer.** Three. `reclaimWithinCohort` (Never by default, LowerPriority or Any) lets a workload that
fits its nominal quota take back quota from borrowing queues. `borrowWithinCohort` lets a workload that needs to
borrow preempt lower-priority borrowers, up to a priority threshold. `withinClusterQueue` (Never, LowerPriority,
LowerOrNewerEqualPriority) lets a workload preempt lower-priority ones in its own queue. In my lab a high-priority
job preempted a low-priority one with reason `InClusterQueue`. Candidates are ordered by borrowing queues first,
then lowest priority, then most recently admitted, and Kueue then minimises the set.

**Follow-up chain.**

1. *And fair sharing?* It replaces first-come borrowing with weighted shares and preempts the queue with the highest
   share first.

**Weak answer and red flags.** Treating pod priority and Kueue priority as the same thing.

**Chapter:** [H11](../08-ai-gpu-infra/11-kueue.md).

</details>

---

### BS-07 Kueue or Volcano for a GPU training platform?

`Platform · senior · choosing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Reasoning from where each system acts.

**Strong spoken answer.** Kueue admits whole jobs against quotas and uses kube-scheduler. Volcano is a second
scheduler with its own job API, gang plugin and queues. I'd default to Kueue because it adds quota and queueing
without replacing a core component, and it integrates the common job types including MPIJob, JobSet and Ray. I'd
choose Volcano when I need gang placement inside the scheduler with HPC plugins, task topology for example, and can
afford a second scheduler on its own node pools. I measured the visible difference: for two whole-cluster jobs,
Kueue's waiting job had no pods, while Volcano's had all 8 pods created and Pending, held by its scheduler.

**Follow-up chain.**

1. *What changes with Kubernetes v1.37?* Native PodGroups with gang scheduling (beta, off by default) plus Kueue for
   quota may remove the reason for a second scheduler.

**Weak answer and red flags.** "Volcano is faster."

**Chapter:** [H12](../08-ai-gpu-infra/12-batch-systems-chargeback.md).

</details>

---

### BS-08 How do you set GPU quotas so GPUs are neither idle nor fought over?

`Platform, ML platform · staff · tenancy`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Combining guarantees with sharing.

**Strong spoken answer.** Two tiers. Each team gets a nominal, guaranteed quota sized to its budget, which it can
always reclaim. Everything else sits in a shared pool split by fair-sharing weights, so idle GPUs are borrowed and
contention resolves by policy rather than negotiation. In the lab, three teams with weights 1, 1 and 2 shared 16 GPUs.
One team alone took all 16. When the others arrived, Kueue preempted six of its jobs and settled at 4, 4 and 8, with
0% idle. On top of that: priorities for production work, preemption contracts and checkpoints for borrowed work, and
a quarterly review of quotas against usage.

**Follow-up chain.**

1. *A team says its quota was stolen.* Show nominal against borrowed: it lost borrowed capacity, by contract.

**Weak answer and red flags.** "Give everyone a fixed quota."

**Chapter:** [H12](../08-ai-gpu-infra/12-batch-systems-chargeback.md).

</details>

---

### BS-09 How would you do chargeback for an internal GPU cloud?

`Platform, FinOps · senior · chargeback`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** What to measure and bill.

**Strong spoken answer.** I bill GPU-hours allocated, not used: an allocated GPU is unavailable to others whether it
is busy or not. I take allocation per team from the queue system, integrating ClusterQueue usage over time, and price
it per GPU-hour from what the platform pays. I report idle capacity separately and decide explicitly how to spread
it. I start with showback, so teams see their numbers before money moves, and report utilisation alongside as an
efficiency metric. In my lab a one-minute window split 25%, 25% and 50% between three teams with 0% idle.

**Follow-up chain.**

1. *Borrowed versus reserved?* Charge nominal quota at the reserved rate whether used or not, and borrowed hours at a
   lower, preemptible rate.

**Weak answer and red flags.** Billing by GPU utilisation percentage.

**Chapter:** [H12](../08-ai-gpu-infra/12-batch-systems-chargeback.md).

</details>

---

### BS-10 What does Run:ai add over open-source batch systems?

`ML platform · senior · products`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing the product's model without marketing.

**Strong spoken answer.** It is a product built around a workload scheduler that always handles pod groups. Its
organisational model has projects and departments, each with a deserved quota per node pool, over-quota sharing by
weight, a hard Limit, and ranks. It adds GPU fractions, dynamic fractions, time-slicing and memory swap, plus a UI
and support. The scheduler part is open source as KAI Scheduler. I'd choose it when an organisation wants a managed
product rather than assembling Kueue, quotas and dashboards itself, and accepts the licence and lock-in.

**Follow-up chain.**

1. *How does deserved quota differ from Kueue's nominal quota?* Similar idea. Run:ai forbids non-preemptible work
   above deserved quota and shares the remainder by over-quota weight.

**Weak answer and red flags.** "It makes GPUs faster."

**Chapter:** [H12](../08-ai-gpu-infra/12-batch-systems-chargeback.md).

</details>

---

### BS-11 Why is running two schedulers on the same GPU nodes a problem?

`Platform · senior · operations`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Scheduler conflicts.

**Strong spoken answer.** Each scheduler keeps its own view of free capacity and binds its own pods. Two of them on
the same nodes can both decide the last GPUs are free, and one of the bindings then fails at the kubelet. Neither
sees the other's queue or priorities, so preemption and fairness only hold within each scheduler. The usual fix is
one scheduler per node pool, or one scheduler with an admission layer like Kueue on top.

**Follow-up chain.**

1. *YuniKorn's admission controller?* It routes all pods to YuniKorn by default, which avoids mixing at the cost of
   making YuniKorn the scheduler for everything it covers.

**Weak answer and red flags.** "Kubernetes handles it."

**Chapter:** [H12](../08-ai-gpu-infra/12-batch-systems-chargeback.md).

</details>
