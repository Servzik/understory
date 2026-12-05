# H12 Kueue vs Volcano vs YuniKorn vs Run:ai; tenancy and chargeback

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [H11](11-kueue.md) (Kueue), [H6](06-scheduling-gpus.md) (gangs, native PodGroups),
[H8](08-cloud-gpu-infrastructure.md) (GPU-hour prices).

**Progress**

- [ ] I can compare Kueue, Volcano, YuniKorn and Run:ai (KAI) by where they act and what they add
- [ ] I can pick one with a decision framework and say when the default flips
- [ ] I can set quotas so GPUs are neither idle nor fought over
- [ ] I can design showback and chargeback in GPU-hours

## Why this exists

Every platform team running GPUs on Kubernetes eventually picks a batch system and then argues about quotas.
Interviewers ask:

- Which one, and when does the default flip?
- How do you set quotas so GPUs are neither idle nor fought over?

This chapter compares the four systems from their documentation, measures the difference that matters most between
the two open-source families (admission before pods exist against a gang held inside a second scheduler), and
measures fair sharing and showback with Kueue. Lab: `labs/17-kueue/run-h12.sh`, runs 1 and 2 on 2026-12-05, on kind
with two KWOK nodes of 8 GPUs, Volcano v1.16.1 and Kueue v0.21.0.

## Mental model

```text
                    acts on                  scheduler                  gang                         quota model
 Kueue              Workloads (admission)    kube-scheduler             whole quota or none          ClusterQueues, cohorts, fair sharing
 Volcano            PodGroups, pods          its own (volcano)          minMember in the scheduler   Queues: guarantee / deserved / weight / capability
 YuniKorn           applications, pods       its own (admission hook)   taskGroups                   hierarchical queues
 Run:ai / KAI       pod groups (workloads)   its own                    always pod groups            projects and departments: deserved, over-quota weight, limit
 native (v1.37)     PodGroups                kube-scheduler             gang.minCount (beta, off)    none: pair with Kueue
```

Two questions sort them. **Do you want a second scheduler?** Volcano, YuniKorn and Run:ai's scheduler replace
kube-scheduler for their pods; Kueue and native PodGroups do not. **Where does the gang live?** Kueue holds the whole
job before any pod exists; the others hold pods inside the scheduler.

## How it actually works

### Volcano (documentation, measured)

Volcano is a CNCF batch system with its own scheduler, job API (VolcanoJob) and plugins: gang, binpack,
proportion/capacity queues, DRF, task topology, NUMA awareness, heterogeneous devices including MIG. A **PodGroup**
holds a job's pods. With `minMember`, if the cluster cannot run that many pods, none of them is scheduled; its phases
are pending, inqueue, running and unknown. A **Queue** has `guarantee` (reserved, not usable by others), `deserved`
(above it, allocation can be reclaimed), `weight` (deserved computed from weights by the proportion plugin),
`capability` (hard limit), `reclaimable` and `priority`, and may form hierarchies. A `default` queue exists from the
start.

Measured, runs 1 and 2: two VolcanoJobs of 8 tasks × 2 GPUs with `minAvailable: 8`, each needing all 16 GPUs. One
ran all 8 pods (PodGroup `Running`). The other **had all 8 pods created**, none running, PodGroup `Inqueue`, condition
`NotEnoughResources: 8/8 tasks in gang unschedulable: pod group is not ready, 8 Pending, 8 minAvailable`. The deadlock
was prevented in both systems. The difference is where the waiting happens: Kueue's waiting job had no pods (H11),
Volcano's waiting job had Pending pods held by its scheduler. The scheduler's configuration listed the actions
`enqueue, allocate, backfill`.

### YuniKorn (documentation)

Apache YuniKorn is a scheduler with hierarchical queues. Its Helm chart installs the scheduler, a web UI and an
admission controller that routes pods to YuniKorn, delegating their scheduling; `embedAdmissionController=false`
turns that off. Gang scheduling is enabled per application by a `taskGroups` definition: YuniKorn schedules the
application only when its minimum resources can be satisfied, and reserves resources for it in advance. Its
documentation recommends FIFO queue sorting for gang workloads, because other policies can reserve partial resources
for several applications and fragment the cluster. The latest release on 2026-12-05 was v1.10.0. Not measured here.

### NVIDIA Run:ai and KAI Scheduler (documentation)

Run:ai's scheduler is a workload scheduler: it always handles pods as part of a pod group. It creates a queue per
project and node pool, and per department and node pool. Each project and department has a **deserved quota** per
node pool and resource. Non-preemptible workloads cannot exceed it, while preemptible ones may be preempted by
higher-priority work. **Over-quota** resources, the unused capacity of a node pool, are shared by **over-quota
weight**. A **Limit** (Max GPU Device Allocation in the UI) caps deserved plus over-quota. **Rank** orders projects
within a department and departments within a node pool, and over-quota is balanced across departments first, then
within each. Its documentation also covers GPU fractions, dynamic fractions, time-slicing and memory swap.
**KAI Scheduler** is an open-source (Apache-2.0) Kubernetes scheduler for AI workloads; its repository moved from the
NVIDIA organisation to `kai-scheduler/KAI-Scheduler`. It offers gang and hierarchical pod groups, hierarchical
queues with quotas and fairness, bin-packing and spread, and topology-aware scheduling. Not measured here.

### Measured: fair sharing so GPUs are neither idle nor fought over

The lab gave a Kueue Cohort a shared pool of 16 GPUs and three ClusterQueues with no nominal quota of their own and
fair-sharing weights 1, 1 and 2, with fair sharing enabled in Kueue's configuration. Each Job asked for 2 GPUs.

| Step | GPUs held (team a / b / c), runs 1 and 2 |
|---|---|
| Team a submits 8 Jobs alone | 16 / 0 / 0: the whole pool, none idle |
| Teams b and c submit 8 Jobs each | 4 / 4 / 8, reached by preempting 6 of team a's Jobs with reason `InCohortFairSharing` |
| Weighted share reported by each ClusterQueue | 250 / 250 / 250: equal after weighting |
| Pending Jobs at that point | 6 / 6 / 4 |

That is the answer to "neither idle nor fought over" in one table. A team alone gets everything, so GPUs are not idle
while others have no work. When demand arrives, Kueue preempts towards the weights, so nobody has to negotiate. Kueue
calls the resulting state equal weighted shares.

### Measured: showback from queue usage

The lab sampled each ClusterQueue's GPU usage every 5 seconds for about a minute (68 and 69 s), deleted four of team
c's Jobs halfway, and integrated usage over time. Team c's pending Jobs filled the gap at once (runs 1 and 2):

| | GPU-hours | Share | At $5.97 per GPU-hour (H8) |
|---|---|---|---|
| team a | 0.076, 0.077 | 25% | $0.45, $0.46 |
| team b | 0.076, 0.077 | 25% | $0.45, $0.46 |
| team c | 0.151, 0.153 | 50% | $0.90, $0.92 |
| idle | 0.000 | 0% | $0.00 |

A production version takes the same numbers from Kueue's Prometheus metrics for ClusterQueue usage (or from Workload
admissions) and bills
GPU-hours **allocated**, not used: an allocated GPU is unavailable to others whether busy or not. Idle capacity is
then a platform cost that someone decides how to spread.

### Tenancy and chargeback (handbook design guidance)

- **Quota tiers.** Each team gets a nominal (guaranteed) quota matched to its budget, which it can always reclaim. The
  remainder is a shared pool lent by fair-sharing weight. Priorities separate production training from experiments.
- **Contracts.** Publish which work can be preempted (borrowed and low-priority), with what notice, and require
  checkpoints for it (H9).
- **Showback first, chargeback later.** Report GPU-hours allocated per team and per job type, and their idle share,
  before attaching money. Then charge reserved quota at the reservation rate and borrowed hours at a discount.
- **Review quotas against usage.** Teams that never use their nominal quota should lend it; teams always borrowing
  need more nominal quota or a lower priority.

### Choosing (handbook recommendation)

| Situation | Choose | When the default flips |
|---|---|---|
| A Kubernetes platform team, mixed jobs, wants kube-scheduler and native APIs | Kueue (default) | — |
| Gang placement inside the scheduler, HPC plugins (MPI, Spark, task topology), willing to run a second scheduler | Volcano | You need scheduler-level gangs and topology now and native PodGroups are not available |
| Big-data heritage (YARN, Spark), hierarchical queues as the organising idea | YuniKorn | Spark-heavy platform with YARN-style queue management |
| Buying a managed GPU platform with fractions, departments, UI and support | Run:ai (or open-source KAI Scheduler) | Organisation prefers a product over assembling components |
| Kubernetes v1.37+ where gang and topology in kube-scheduler are enough | Native PodGroups, with Kueue for quota | Workload API reaches GA and providers enable it |

The reasoning: Kueue adds quota and admission without replacing anything, so it has the smallest operational
footprint and composes with native PodGroups as they mature. A second scheduler is a real cost. Its pods and
kube-scheduler's pods compete for the same nodes, and it has to track Kubernetes features (DRA, topology) on its own.

## Hands-on

```bash
bash labs/17-kueue/run-h12.sh          # Docker, kind; about 7 minutes; no GPU needed
KEEP=1 bash labs/17-kueue/run-h12.sh   # keep the cluster h12
```

Exercises:

1. Give cq-a a nominal quota of 4 GPUs (and the Cohort 12). Repeat Part 2: what does team a keep, and why?
2. Change the weights to 1, 1, 1. What shares does fair sharing settle at?
3. Create a Volcano Queue with `capability` of 8 GPUs and run one whole-cluster VolcanoJob in it.

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Pods Pending forever with schedulerName volcano | Volcano scheduler down, or the job's queue closed | Volcano pods; Queue state Open |
| Two schedulers place pods on the same nodes and fight | Mixed schedulers without node partitioning | Separate node pools, or one scheduler per pool |
| Team complains its quota is "stolen" | Fair-sharing preemption of borrowed work | Show nominal against borrowed; preemption contracts |
| GPUs idle while jobs wait | Nominal quotas with no cohort or lending | Cohorts, lending limits, a shared pool |
| Showback disputes | Billing used instead of allocated, or idle not attributed | Bill allocated GPU-hours; report idle separately |

## Trade-offs and alternatives

| Option | Gains | Costs |
|---|---|---|
| Kueue | Native, smallest footprint, wide integrations | Admission only; gangs at quota level |
| Volcano | Scheduler-level gangs, HPC plugins | Second scheduler; pods exist while waiting |
| YuniKorn | Hierarchical queues, YARN familiarity | Second scheduler via admission hook |
| Run:ai | Product: fractions, departments, UI, support | Licence; vendor lock-in |
| Fair sharing | No idle, no negotiation | Preemption of borrowed work |

## Production and senior notes

- **Start with Kueue unless something specific requires a scheduler change.** Revisit when native PodGroups go GA.
- **One scheduler per node pool.** If you run Volcano or YuniKorn, give it its own GPU pools.
- **Quota is policy; make it visible.** Dashboards of nominal, borrowed, preempted and pending per team stop most
  arguments before they start.
- **Charge for allocation, report utilisation.** Allocation is what others cannot use; utilisation is what the team
  should improve.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Kueue and Volcano are interchangeable." | Kueue admits; Volcano schedules. The waiting job had 0 pods in Kueue, 8 Pending pods in Volcano (measured). |
| "Fair sharing means equal GPUs." | Weighted: 4 / 4 / 8 for weights 1 / 1 / 2 (measured). |
| "Quota stops GPUs from idling." | Fixed quotas idle unless lent; the shared pool in the lab had 0% idle. |
| "Chargeback should use GPU utilisation." | Bill allocation; utilisation is a separate efficiency metric. |

## Interview section

### Say it out loud (about 60 seconds)

> Kueue admits whole jobs against quotas and leaves placement to kube-scheduler. Volcano, YuniKorn and Run:ai run
> their own schedulers with gangs, queues and plugins. I ran two whole-cluster jobs in each family. Both prevented the
> deadlock, but Kueue's waiting job had no pods while Volcano's had eight Pending pods held by its scheduler. My
> default is Kueue, because it adds quota without replacing anything. It flips to Volcano for scheduler-level gangs
> and HPC plugins, YuniKorn for YARN-style queues, and Run:ai if the company wants a product with fractions and
> departments. For quotas, I give each team a guaranteed nominal quota and put the rest in a shared pool split by
> fair-sharing weight. In the lab one team took all 16 GPUs alone, then Kueue preempted it down to 4, 4 and 8 as
> the others arrived. I bill allocated GPU-hours from queue usage, with idle reported separately.

### Fundamental

**Q1. What is the core difference between Kueue and Volcano?** Kueue is an admission controller for workloads that
uses kube-scheduler. Volcano is a scheduler with its own job API, queues and gang plugin.

### Senior

**Q2. How do you set quotas so GPUs are neither idle nor fought over?** Guaranteed nominal quota per team, sized to
budget and always reclaimable; everything else in a shared cohort pool divided by fair-sharing weights; preemption
contracts for borrowed work; quotas reviewed against measured usage.

### Staff

**Q3. A company runs Volcano for MPI jobs and Kueue for everything else, on the same GPU nodes. What do you do?**
Separate node pools per scheduler first, so they stop competing for the same nodes. Then decide whether native
PodGroups plus Kueue cover MPI's gang needs (Kueue integrates MPIJob), so one control plane can be removed. Measure
queue time and utilisation before and after.

## One-screen cheat sheet

| | |
|---|---|
| Kueue | admission, kube-scheduler, whole quota or none; waiting job 0 pods (H11) |
| Volcano | own scheduler; PodGroup minMember; Queue guarantee/deserved/weight/capability; waiting job 8 Pending pods (measured) |
| YuniKorn | own scheduler via admission hook; hierarchical queues; gangs via taskGroups (FIFO) |
| Run:ai / KAI | workload scheduler; deserved quota, over-quota weight, limit, rank; KAI open source |
| Fair sharing | weights 1/1/2 → 4/4/8 of 16 GPUs; preemption reason InCohortFairSharing (measured) |
| Showback | integrate allocated GPU usage per queue; bill allocated; report idle |
| Default | Kueue; flip for scheduler-level gangs (Volcano), YARN queues (YuniKorn), product (Run:ai) |

## Self-check

1. Why did Volcano's waiting job have pods and Kueue's not?
2. Why did team a lose 6 Jobs in Part 2?

<details markdown="1"><summary>Answers</summary>

1. Kueue keeps a job suspended until its quota is reserved, so no pods are created. Volcano lets the job controller
   create pods and holds them in its scheduler until the gang can be placed.
2. It held all 16 GPUs while its weighted fair share was 4 once b and c had demand; Kueue preempted 6 two-GPU Jobs to
   bring it to 4.

</details>

## Sources

- Volcano documentation: introduction, PodGroup, Queue, VolcanoJob; installation.
  <https://volcano.sh/en/docs/>, <https://github.com/volcano-sh/volcano>
- Apache YuniKorn documentation: get started; gang scheduling; queue configuration.
  <https://yunikorn.apache.org/docs/>, <https://yunikorn.apache.org/docs/user_guide/gang_scheduling/>
- NVIDIA Run:ai documentation: The NVIDIA Run:ai Scheduler: Concepts and Principles.
  <https://run-ai-docs.nvidia.com/saas/platform-management/runai-scheduler/scheduling/concepts-and-principles>
- KAI Scheduler. <https://github.com/kai-scheduler/KAI-Scheduler>
- Kueue documentation: Fair Sharing; Cohort. <https://kueue.sigs.k8s.io/docs/concepts/fair_sharing/>
- Handbook lab: `labs/17-kueue/run-h12.sh`, runs 1 and 2 on 2026-12-05 (kind v0.33.0, `kindest/node:v1.37.0`,
  Volcano v1.16.1, Kueue v0.21.0, KWOK v0.8.0).
