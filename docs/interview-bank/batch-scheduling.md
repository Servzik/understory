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
