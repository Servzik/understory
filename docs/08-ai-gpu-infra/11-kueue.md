# H11 Kueue in depth

**Reading time:** 35 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [H6](06-scheduling-gpus.md) (gangs and the deadlock), [K6](../11-system-design/06-gpu-cloud.md)
(designing a GPU cloud).

**Progress**

- [ ] I can model teams and GPUs with ResourceFlavors, ClusterQueues, LocalQueues and cohorts
- [ ] I can explain borrowing, reclaim and priority preemption, and read the conditions Kueue writes
- [ ] I can say what Kueue does and what it leaves to the scheduler and the autoscaler
- [ ] I can explain how quota admission prevents the H6 deadlock, and when it does not

## Why this exists

The default scheduler places pods; it does not decide whether a job should run at all. H6 showed two consequences:
two jobs that each need the whole cluster deadlock at half each, and nothing stops one team taking every GPU. A
shared GPU cluster needs a layer above the scheduler that holds jobs in queues, admits whole jobs against quotas, lets
idle quota be borrowed and taken back, and preempts by policy. Interviewers ask:

- Why is the default scheduler not enough?
- How do borrowing and reclaim work?
- How does Kueue interact with the scheduler and the autoscaler?

This chapter measures Kueue v0.21.0 on a kind cluster with two KWOK nodes of 8 GPUs shared by two teams. Lab:
`labs/17-kueue/run-h11.sh`, runs 1 and 2 on 2026-12-05, 12/12 checks each.

## Mental model

```text
 Job (queue-name label) ──► created suspended ──► Workload (Kueue's unit of admission: pod sets × requests)
                                                       │
     LocalQueue (namespace) ──► ClusterQueue (quota per ResourceFlavor; cohort; preemption policy)
                                                       │  fits nominal quota? borrow from the cohort? preempt?
                                                       ▼
                       admitted: Kueue unsuspends the Job and injects the flavor's node labels and tolerations
                                                       │
                           kube-scheduler places the pods   ·   the autoscaler adds nodes (ProvisioningRequest check)
```

Kueue decides **when** a job starts and with which flavor of capacity. The scheduler still decides **where** each pod
goes. The autoscaler still decides **how many** nodes exist.

## How it actually works

### What Kueue is (documentation)

Kueue manages quotas and how jobs consume them. It decides when a job should wait, when it should be admitted (its
pods may be created) and when it should be preempted (its pods deleted). It runs on a vanilla cluster and does not
replace the scheduler, the autoscaler or job controllers. Its documentation names its own scope: queueing with
StrictFIFO or BestEffortFIFO, fair sharing, cohorts and preemption policies, flavor fungibility, admission checks
(including cluster-autoscaler ProvisioningRequests), all-or-nothing with ready pods, multi-cluster dispatch
(MultiKueue) and topology-aware scheduling. It integrates with batch Job, JobSet, Kubeflow MPIJob and TrainJob, Ray,
LeaderWorkerSet, plain Pods, Deployments and StatefulSets, among others.

The lab's API server listed the kinds AdmissionCheck, ClusterQueue, Cohort, LocalQueue, MultiKueueCluster,
MultiKueueConfig, ProvisioningRequestConfig, ResourceFlavor, Topology, Workload and WorkloadPriorityClass
(`kueue.x-k8s.io`, measured).

### The objects (documentation)

- **ResourceFlavor**: a kind of capacity, such as "A100 nodes". Its `nodeLabels` and `tolerations` are injected into
  admitted pods, so the scheduler sends them there.
- **ClusterQueue**: cluster-scoped quota. `resourceGroups` list resources and, per flavor, a `nominalQuota`, an
  optional `borrowingLimit` (how much it may borrow) and `lendingLimit` (how much of its idle quota others may use).
  `namespaceSelector` says which namespaces may use it, `cohortName` puts it in a cohort, `preemption` sets policies,
  `flavorFungibility` controls trying the next flavor, and `stopPolicy` holds or drains admission.
- **LocalQueue**: the namespaced queue users submit to, pointing at one ClusterQueue. A job joins it with the label
  `kueue.x-k8s.io/queue-name`.
- **Cohort**: ClusterQueues that may borrow each other's unused nominal quota.
- **Workload**: Kueue's unit of admission, created for each job: its pod sets and their requests, its priority, and
  conditions such as `QuotaReserved`, `Admitted`, `Evicted` and `Preempted`. Setting `active: false` evicts it
  without requeueing.
- **WorkloadPriorityClass**: a priority for queueing and preemption that is independent of pod priority.
- **AdmissionCheck**: an extra gate after quota is reserved. All applicable checks run concurrently and must pass
  before admission; the ProvisioningRequest check asks the cluster autoscaler for capacity first.

The lab's queues: one flavor `a100` (node label `handbook.example/gpu-model: a100`), and ClusterQueues `cq-a` and
`cq-b`, each with 8 GPUs of nominal quota, in cohort `research`, with `reclaimWithinCohort: Any` and
`withinClusterQueue: LowerPriority`. Physical capacity was 16 GPUs, equal to the total quota.

### Measured: admission, borrowing, reclaim, priority

Runs 1 and 2 (`a1`, `a2`, `a3` are team-a Jobs of 4 pods × 2 GPUs; `b1` is team-b's):

| Step | What happened |
|---|---|
| Create `a1` | Kueue's webhook set `suspend: true` (server-side dry run); admitted 0.8 s after creation; 4 pods running with `nodeSelector` `handbook.example/gpu-model: a100` injected; `cq-a` 8 GPUs used, 0 borrowed |
| Create `a2` (over `cq-a`'s nominal 8) | admitted by **borrowing** `cq-b`'s idle quota: `cq-a` 16 used, 8 borrowed |
| `b1` arrives in team-b | admitted 0.7 and 1.7 s after creation by **reclaiming**: `a2` got `Evicted` (reason `Preempted`) and `Preempted` (reason `InCohortReclamation`, "due to reclamation within the cohort"), was suspended again and its pods were deleted; `a1`, within nominal quota, kept running; no queue borrowing |
| `b1` deleted | `a2` re-admitted on its own (borrowing again) |
| High-priority `a3` arrives in team-a | admitted; `a2`, low priority, preempted with reason `InClusterQueue` ("due to prioritization in the ClusterQueue"); `a1` kept running |

Kueue's documentation explains the choices. A workload that fits its ClusterQueue's nominal quota may preempt
workloads of ClusterQueues that are borrowing (`reclaimWithinCohort`). Candidates are ordered by workloads from
borrowing queues first, then lowest priority, then most recently admitted, and the target set is minimised
afterwards. That is why the borrowing `a2` went for `b1`, and the more recently admitted `a2` went for `a3`.

### Measured: the H6 deadlock, with quota

Two Jobs of 8 pods × 2 GPUs, each needing all 16 GPUs, one per team. The same pair deadlocked at half each without
gangs in H6. With Kueue, in both runs, one Job was admitted with all 8 pods running. The other stayed suspended with
**no pods at all**, and its Workload's `QuotaReserved` condition read `WaitingForQuota: ... insufficient unused quota
for nvidia.com/gpu in flavor a100, 16 more needed`.

Quota admission is a gang guarantee at the quota level: unless a job opts into partial admission (a Kueue feature
that runs it with reduced parallelism), Kueue reserves its whole quota or none. It prevents the deadlock only while
quota matches what the scheduler can actually place.

### Measured: when quota and capacity disagree

Kueue's documentation warns that a pair of all-or-nothing jobs may still deadlock "if the physical availability of
resources do not match the configured quotas". Its answer is `waitForPodsReady`: if an admitted workload's pods are
not all ready within a timeout, it is evicted and requeued, with exponential backoff counted in `.status.requeueState`.

The lab cordoned one node, leaving 8 physical GPUs while quota still said 16, and enabled `waitForPodsReady` with a
40-second timeout. A Job of 8 pods × 2 GPUs was admitted, 4 pods ran and 4 were Pending
(`1 Insufficient nvidia.com/gpu, ... 1 node(s) were unschedulable`). About 40 seconds after creation (39 to 41 s
across runs) Kueue evicted it with `PodsReadyTimeout: Exceeded the PodsReady timeout` and requeued it. Without that
setting, the half-placed Job would have held 8 GPUs indefinitely.

### Kueue, the scheduler and the autoscaler (documentation)

- **Scheduler.** Kueue never binds pods. It unsuspends the job and injects the flavor's node labels and tolerations,
  and kube-scheduler places the pods (Part 1). Topology-aware scheduling (Kueue's own feature) and native PodGroups
  (H6) refine placement.
- **Autoscaler.** With a ProvisioningRequest admission check, Kueue reserves quota and then asks the cluster
  autoscaler to provision the nodes for the whole workload. It admits only when that succeeds, so a job does not
  start on half the capacity. Without it, an admitted job's pending pods trigger normal scale-up, pod by pod.
- **Fair sharing** (stable since Kueue v0.7) replaces first-come borrowing with weighted shares of the borrowable
  quota, preempting the queue with the highest share first. **Admission fair sharing** orders admission by recent
  usage.

## Hands-on

```bash
bash labs/17-kueue/run-h11.sh          # Docker, kind; about 6 minutes; no GPU needed
KEEP=1 bash labs/17-kueue/run-h11.sh   # keep the cluster h11
```

Exercises:

1. Set `lendingLimit: 4` on `cq-b` and repeat Part 2. How much does `a2` get?
2. Change `reclaimWithinCohort` to `Never`. What happens to `b1` in Part 3?
3. Enable fair sharing in the Kueue configuration with weights 1 and 2, and repeat Parts 2 and 3.
4. Remove `waitForPodsReady` and repeat Part 6. How long does the half-placed Job hold its GPUs?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Job never starts, `suspend: true` | Waiting for quota | Workload `QuotaReserved` message (`insufficient unused quota ... N more needed`) |
| Job ignored by Kueue | No `kueue.x-k8s.io/queue-name` label, or the framework not enabled | Label it; `integrations.frameworks`; consider `manageJobsWithoutQueueName` |
| ClusterQueue inactive | Missing ResourceFlavor or AdmissionCheck | `kubectl get clusterqueue`: Active condition |
| Admitted but pods Pending | Quota above physical capacity or wrong flavor labels | `waitForPodsReady`; ProvisioningRequest; correct quotas |
| Jobs evicted repeatedly | Reclaim or priority preemption | Workload `Preempted` reason (`InCohortReclamation`, `InClusterQueue`); borrowing limits |
| One team waits while GPUs idle | No cohort, or `lendingLimit` 0 | Put queues in a cohort; allow lending |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Kueue | Native, uses kube-scheduler, wide job integrations | Admission, not placement; gangs at quota level |
| Native PodGroups (H6) | In-scheduler gangs and topology | Beta and off by default in v1.37 |
| Volcano / YuniKorn (H12) | Own schedulers with queues and gangs | A second scheduler for those pods |
| Borrowing with reclaim | Idle quota used | Borrowed work is preempted; needs checkpoints |
| Fair sharing | Balanced shares | More preemption; harder to predict |

## Production and senior notes

- **Keep quota no larger than capacity, or use waitForPodsReady or ProvisioningRequests.** Quota above capacity
  brings the deadlock back.
- **Make borrowed work cheap to lose.** Reclaim deletes the borrower's pods: checkpoint often (H9) and prefer
  borrowing for preemptible jobs.
- **Read the Workload, not the Job.** Every decision Kueue makes is a condition on the Workload with a reason and a
  message.
- **Watch the queues.** Pending workloads per ClusterQueue, borrowing, preemptions by reason and admission wait time
  are the platform's SLOs (H12).

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Kueue is a scheduler." | It admits workloads; kube-scheduler places pods (measured node selector injection). |
| "Quotas prevent deadlocks." | Only when quota matches placeable capacity; the lab showed the other case and its fix. |
| "Borrowed quota is yours." | It was taken back in under 2 seconds when the lender needed it (measured). |
| "Priority means pod priority." | Kueue uses WorkloadPriorityClass for queueing and preemption. |

## Interview section

### Say it out loud (about 60 seconds)

> The scheduler places pods but never asks whether a job should run, so on a shared GPU cluster jobs half-start and
> one team can take everything. Kueue sits above it. A job is created suspended, becomes a Workload, and is admitted
> only when its whole quota fits its ClusterQueue, or can be borrowed from idle queues in the cohort. Then Kueue
> unsuspends it and injects the flavor's node labels, and kube-scheduler places the pods. I measured that on kind
> with two teams of 8 GPUs. One team borrowed the other's idle 8. When the lender submitted work, Kueue preempted the
> borrower within two seconds with reason InCohortReclamation. Two whole-cluster jobs that deadlock without gangs
> were handled cleanly: one ran, the other waited with zero pods. Quota above real capacity can still half-place a
> job; waitForPodsReady evicted mine after 40 seconds. For autoscaling, a ProvisioningRequest admission check gets
> nodes before admitting.

### Fundamental

**Q1. What are ResourceFlavor, ClusterQueue and LocalQueue?** A kind of capacity, with the node labels Kueue
injects; cluster-scoped quota per flavor with cohort and preemption policy; and the namespaced queue users submit
to.

### Senior

**Q2. How do borrowing and reclaim work?** ClusterQueues in a cohort may use each other's unused nominal quota, up
to `borrowingLimit` and the lender's `lendingLimit`. When the lender's workload fits its own nominal quota and
`reclaimWithinCohort` allows it, Kueue preempts workloads from borrowing queues. Those are evicted with reason
`InCohortReclamation`, suspended and requeued.

**Q3. Why can a Kueue-managed job still sit half-scheduled?** Kueue admits against quota, not capacity. If quotas
exceed what the scheduler can place (cordons, wrong labels, fragmentation), pods stay Pending.
`waitForPodsReady` evicts and requeues such workloads, and ProvisioningRequests get capacity before admission.

### Staff

**Q4. Design queueing for a 2,000-GPU cluster shared by 12 teams.** One flavor per GPU model, ClusterQueues per team
with nominal quota from budget, and cohorts per business unit with lending limits. Fair sharing within cohorts,
WorkloadPriorityClasses for production training, and preemption policies documented as contracts. waitForPodsReady
and ProvisioningRequests keep quota and capacity aligned. Pending-workload and borrowing metrics go on dashboards,
alongside showback by team (H12).

## One-screen cheat sheet

| | |
|---|---|
| Flow | Job (queue-name label) → suspended → Workload → ClusterQueue admits → unsuspend + node labels → kube-scheduler |
| Objects | ResourceFlavor · ClusterQueue (nominalQuota, borrowingLimit, lendingLimit, cohortName, preemption) · LocalQueue · Workload · WorkloadPriorityClass · AdmissionCheck |
| Preemption | reclaimWithinCohort (Never/LowerPriority/Any), borrowWithinCohort, withinClusterQueue (Never/LowerPriority/LowerOrNewerEqualPriority) |
| Reasons | `InCohortReclamation`, `InClusterQueue`, `PodsReadyTimeout` |
| Measured | admit 0.8 s; borrow 8; reclaim in 0.7 to 1.7 s; whole-cluster pair → one runs, other 0 pods; waitForPodsReady eviction at 40 s |
| Autoscaler | ProvisioningRequest admission check |
| Fair sharing | weighted shares of borrowable quota (stable since v0.7) |

## Self-check

1. Why was `a1` not preempted in Part 3?
2. What would have happened in Part 6 without `waitForPodsReady`?
3. Why did the second whole-cluster Job have no pods?

<details markdown="1"><summary>Answers</summary>

1. It used only `cq-a`'s nominal quota. Reclaim targets workloads of borrowing queues, and `a2` alone covered
   `b1`'s need.
2. The Job would have stayed admitted with 4 of 8 pods running, holding 8 GPUs without making progress.
3. Kueue keeps a Job suspended until its whole quota is reserved, so no pods are created while it waits.

</details>

## Sources

- Kueue documentation: Overview; Concepts: Resource Flavor, Cluster Queue, Local Queue, Workload, Preemption, Fair
  Sharing, Admission Check. <https://kueue.sigs.k8s.io/docs/overview/>, <https://kueue.sigs.k8s.io/docs/concepts/>
- Kueue documentation: Setup All-or-nothing with ready Pods (`waitForPodsReady`).
  <https://kueue.sigs.k8s.io/docs/tasks/manage/setup_wait_for_pods_ready/>
- kubernetes-sigs/kueue v0.21.0 release (manifests). <https://github.com/kubernetes-sigs/kueue/releases/tag/v0.21.0>
- Handbook lab: `labs/17-kueue/run-h11.sh`, runs 1 and 2 on 2026-12-05 (kind v0.33.0, `kindest/node:v1.37.0`, Kueue
  v0.21.0, KWOK v0.8.0).
