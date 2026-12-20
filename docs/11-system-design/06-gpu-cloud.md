# K6 Design: a GPU cloud for ML teams

**Reading time:** 30 minutes · **Priority:** P0 (written at P2 depth) · **Last verified:** 2026-12-02
**Prerequisites:** [K0](00-method-and-rubric.md) (the method); [K1](01-multi-tenant-kubernetes.md) (tenancy on
Kubernetes); [K3](03-cicd-platform.md) (sizing a shared fleet by simulation); [C6](../03-kubernetes/06-scheduler.md)
(the scheduler). This chapter stays at the depth a system design interview needs and labels everything about GPUs as
documentation or simulation. [Part H](../08-ai-gpu-infra/index.md) has the measurements: [H6](../08-ai-gpu-infra/06-scheduling-gpus.md)
(gang scheduling, topology), [H11](../08-ai-gpu-infra/11-kueue.md) (quotas, borrowing and preemption in Kueue).

**Progress**

- [ ] I can run prompt SD-16 ("a shared GPU cluster for 20 ML teams") in 45 minutes
- [ ] I can explain why distributed training needs all-or-nothing (gang) admission
- [ ] I can compare strict quotas, borrowing and preemption by wait, utilisation and lost work
- [ ] I can explain fragmentation and why placement policy matters for large jobs
- [ ] I ran the lab and can explain every PASS line

## Why this exists

GPUs are the most expensive thing most platforms run, and ML teams' demand is bursty: a team trains hard for a week,
then evaluates for a week. Static per-team allocations leave GPUs idle while other teams queue. Pooling them raises
three questions that ordinary CPU scheduling rarely forces. How do teams share fairly and get their quota back
quickly? How do distributed jobs that need many GPUs at once avoid holding half of what they need? How do you keep
whole nodes free for large jobs? This chapter works prompt SD-16 of the [design bank](../interview-bank/system-design.md)
through K0's structure. Its lab is a seeded scheduling simulation, checked against queueing theory, because there is
no GPU here. Part H measures the same questions on simulated GPU nodes ([H7](../08-ai-gpu-infra/07-simulated-gpu-nodes.md),
[H11](../08-ai-gpu-infra/11-kueue.md)).

## Mental model

```text
 GPUs in Kubernetes   an extended resource from a device plugin (nvidia.com/gpu): whole units, set in limits,
                      requests equal to limits; no overcommit by default
 sharing a GPU        time-slicing (replicas of one GPU; no memory or fault isolation) or MIG (hardware partitions
                      with isolation, on supported GPUs)
 job shapes           1-GPU notebooks and fine-tunes; 8-GPU single-node training; multi-node gangs (16, 32, ...)
 admission            a queueing layer (Kueue) decides when a job may start: quotas per team (ClusterQueue),
                      borrowing in a cohort, preemption to reclaim, all-or-nothing for gangs
 placement            the scheduler decides where: packing keeps whole nodes free; spreading fragments them
 the cost unit        GPU-hours allocated, and GPU-hours lost to preemption or idle holds
```

## How it actually works

### The lab

`labs/21-system-design/run-k6.sh` runs `k6sim.py`, a discrete-event simulation of a 128-GPU cluster (16 nodes of 8).
Its assumptions:

- four teams, each with a nominal quota of 32 GPUs, in one cohort;
- bursty demand averaging 75% of the cluster, each team bursting for six hours a day at a different time;
- job sizes from 1 to 32 GPUs; exponential durations averaging 2 hours;
- best-effort FIFO admission, as in Kueue's BestEffortFIFO.

A job under 8 GPUs runs on one node; 8 or more needs whole free nodes. Everything is **simulated or computed**. The
simulator was first checked against Erlang C in a case that reduces to an M/M/32 queue. A 3,000-hour run was 10-15%
off, too short for a queue that busy; 30,000 hours agreed within 3%. Each policy then runs 10 seeded weeks. Runs 2 and
3 printed identical output (5 checks passed in each).

### Clarify (minutes 0-5)

- **Workloads**: interactive notebooks, fine-tuning, multi-node pre-training, batch inference, online serving?
  Serving belongs in a separate pool with its own SLOs (SD-17).
- **Job sizes and lengths**: the largest gang sets the placement problem.
- **Fairness rules**: guaranteed quotas per team? May idle quota be borrowed? May borrowers be preempted?
- **Checkpointing**: can jobs resume from a checkpoint? That decides what preemption costs.
- **Hardware**: GPU types (MIG-capable or not), interconnect between nodes for multi-node jobs.

### Numbers (minutes 5-10, computed)

```text
capacity                 16 nodes x 8 GPUs = 128 GPUs = 21,504 GPU-hours a week
offered load             4 teams x 24 GPUs busy on average = 96 GPUs = 75%
job mix                  mean 4.68 GPUs per job, 2 h: about 9.4 GPU-hours per job
team bursts              6 h a day at 2.3x its average rate
(assumptions of the lab; replace them with the cluster's own history)
```

Utilisation is the business metric, because every idle GPU-hour costs real money. Wait time is the user metric. The
design trades them against lost work from preemption.

### Interface (minutes 10-15)

Teams submit jobs to a queue named for them (a LocalQueue pointing at their ClusterQueue). A job declares its GPUs,
type and whether it is preemptible. Quotas, borrowing limits and priorities are platform configuration in Git.
Dashboards per team show allocated against quota, queue time and preemptions.

### High-level design (minutes 15-27)

```text
 teams -> LocalQueues -> ClusterQueues (nominal quota per team, GPU flavours) in one cohort (borrowing)
                                 |  Kueue admits whole workloads (all-or-nothing for gangs)
                                 v
 kube-scheduler with packing for GPUs -> node pools by GPU type (training: whole nodes; small jobs and notebooks:
                                        MIG or time-sliced GPUs, separate from training nodes)
 checkpoints to object storage; preemption reclaims borrowed GPUs when an owner needs its quota
 serving on its own pool with autoscaling (SD-17), not in the training queue
```

Kueue's documentation describes the pieces:

- **Cohorts**: ClusterQueues in one cohort can borrow each other's unused quota, within limits.
- **Preemption**: reclaiming borrowed quota within the cohort, or preempting within a queue by priority.
- **All-or-nothing scheduling** (`waitForPodsReady`): evicts and requeues a workload if not all of its pods are ready
  within a timeout. The documentation notes that without it, a pair of jobs that need all their pods at once may
  deadlock.

### Deep dive 1: gangs and deadlock (computed)

Two jobs each need 12 pods of 8 GPUs (96 GPUs) on a 128-GPU cluster. A pod-by-pod scheduler, alternating between them:

```text
pod by pod          job A 8 of 12 pods, job B 8 of 12 pods: all 128 GPUs held, neither can start
all-or-nothing      job A 12 pods on 96 GPUs, 32 free; job B waits for A
(computed, run-k6.sh section 2)
```

Without gang admission, the cluster is full and doing nothing. Real schedulers reach this more slowly, by partial
placement over time, but the result is the same: GPUs held idle until a timeout or a person intervenes. Admit whole
workloads (Kueue all-or-nothing), and set a timeout that evicts and requeues a workload whose pods do not all become
ready.

### Deep dive 2: quotas, borrowing and preemption (simulated)

```text
policy                         allocated   wait p95 (worst week)   16+ GPU jobs p95   preemptions / lost GPU-h a week
strict quotas                  66%         10.9 h (17.2)           42.5 h             0 / 0
borrowing unused quota         71%         0.52 h (1.74)           3.1 h              0 / 0
+ preemption, 30-min ckpts     72%         0.19 h (0.46)           3.8 h              93 / 141
+ preemption, no checkpoints   73%         0.19 h (0.77)           4.9 h              98 / 355
(simulated, 10 seeded weeks each; offered load 75%; allocated is below 75% because work queued at the end of each
week is not counted)
```

What this shows:

- **Strict quotas waste GPUs.** A bursting team queued for hours while other teams' quota sat idle.
- **Large jobs starve under strict quotas.** A 32-GPU job needs the team's whole quota free at once, and under
  best-effort FIFO the team's smaller jobs keep starting ahead of it: a p95 of 42.5 hours. StrictFIFO, reservations or
  priority are the usual fixes (practice).
- **Borrowing alone cut the p95 wait about 20-fold.** But a team returning from a quiet period waits for borrowers to
  finish.
- **Preemption reclaims quota quickly, and its price is lost work**: 141 GPU-hours a week with 30-minute checkpoints,
  355 without. Checkpointing is what makes preemption affordable. Size its interval against the restart cost.

### Deep dive 3: fragmentation and placement (simulated)

```text
borrowing, small jobs packed onto the fullest node    16+ GPU jobs p95 3.1 h
borrowing, small jobs spread onto the emptiest node   16+ GPU jobs p95 17.2 h   (all jobs p95 0.52 -> 2.54 h)
(simulated, same load)
```

Spreading 1- to 4-GPU jobs left few whole nodes free, so multi-node jobs waited more than five times longer at the same
load. Pack small GPU jobs, or give them their own pool, with MIG or time-sliced GPUs, so training nodes stay whole.
NVIDIA's documentation distinguishes the two sharing modes: time-slicing hands out replicas of a GPU with no memory or
fault isolation between them, while MIG partitions supported GPUs with isolation.

### Failure analysis (minutes 37-42)

```text
 partial gang           GPUs held idle: all-or-nothing admission with a timeout that evicts and requeues
 node or GPU failure    a multi-node job fails as a whole: checkpoints, automatic resubmission, health checks on GPUs
 preemption storms      reclaim only borrowed quota; priorities; minimum run time before preemption (practice)
 starving large jobs    reservations or StrictFIFO for large workloads; scheduled windows (practice)
 a team hoards quota    utilisation per team, idle reclamation for notebooks, showback
 quota out of date      review quotas against use each quarter
 cloud capacity         GPU instances may not be available on demand: reservations and quotas planned ahead (D10)
```

### Operations (minutes 42-45)

SLIs: queue time per team and per job size, GPU allocation and actual GPU busy time (allocated is not busy), and
preemptions and lost GPU-hours. Showback per team. Quota reviews. A runbook for stuck gangs and failed nodes.

## Hands-on

```bash
bash labs/21-system-design/run-k6.sh                         # about 20 seconds; Python 3 only
python3 labs/21-system-design/k6sim.py run preempt binpack 2 # checkpoints every 2 hours
python3 labs/21-system-design/k6sim.py deadlock
```

Break-it exercises (predict first):

1. Raise the offered load to 90% (change the teams' average in `k6sim.py`). Which policy degrades first?
2. Checkpoint every 2 hours. How much work does preemption lose now?
3. Remove the 32-GPU jobs. What happens to the strict-quota p95?
4. Give one team a nominal quota of 64 and the others 21. Who waits?
5. Make the queue strict FIFO (stop at the first job that does not fit). What happens to large jobs and to the
   overall wait?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Cluster full, nothing training | Partial gangs holding GPUs | Pods pending for jobs with some pods running | All-or-nothing admission, timeouts |
| A team queues for hours while GPUs are idle | Strict quotas without borrowing | Idle GPUs in other queues | Cohort borrowing with limits |
| Large jobs never start | Smaller jobs backfill ahead; fragmented nodes | Queue position, whole free nodes | Reservations or strict FIFO for large jobs; packing; separate pools |
| Teams complain of lost training time | Preemption without checkpoints | Preemption events, restart counts | Checkpoints; reclaim only borrowed quota |
| High allocation, low GPU busy time | Idle notebooks, data-loading stalls | GPU busy metrics against allocation | Idle reclamation, sharing for small jobs |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Dedicated GPUs per team | Predictable, simple | Idle capacity during quiet periods |
| Shared pool, strict quotas | Fair, simple | Waiting while others idle (simulated: p95 11 h) |
| Borrowing in a cohort | High utilisation, short waits | Owners wait for borrowers unless preemption |
| Borrowing plus preemption | Owners get quota back quickly | Lost work unless checkpointed |
| Packing placement | Whole nodes stay free for gangs | Hot nodes; less spread for resilience |
| GPU sharing (MIG, time-slicing) | Small jobs stop wasting whole GPUs | Isolation (none for time-slicing), hardware limits |

Default for SD-16: one cohort with per-team nominal quotas and borrowing, preemption only of borrowed quota with
mandatory checkpoints, all-or-nothing admission, packing placement, a separate pool for small and interactive work, and
serving outside the training queue.

## Production concerns

- **Checkpointing is a platform feature**: libraries, storage and documentation so every team can resume.
- **Allocated is not busy**: measure GPU busy time too, or idle notebooks look like demand.
- **Large-job policy**: reservations or windows, or they starve behind small jobs.
- **Capacity planning** with the cluster's own history; GPU capacity in the cloud may need reservations.
- **Cost**: showback per team in GPU-hours, including preempted work.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Quotas per team are fair, so they are efficient." | Strict quotas allocated 66% against 72% with borrowing, and waits were 20 times longer. |
| "The scheduler will place distributed jobs eventually." | Two gang jobs placed pod by pod held all 128 GPUs and neither started. |
| "Preemption is free capacity." | It cost 141 GPU-hours a week with 30-minute checkpoints, 355 without. |
| "Spreading is safer." | It fragmented nodes: large jobs waited 17 h at p95 instead of 3 h. |
| "Time-slicing a GPU is like MIG." | Time-slicing gives no memory or fault isolation; MIG partitions with isolation. |

## Interview section

### Say it out loud (about 60 seconds)

> I would pool the GPUs behind a queueing layer like Kueue: a ClusterQueue per team with a nominal quota, all in one
> cohort so idle quota can be borrowed, and preemption that only reclaims borrowed GPUs from jobs that checkpoint.
> Distributed jobs are admitted all-or-nothing: placed pod by pod, two 96-GPU jobs on 128 GPUs each held 8 of 12
> nodes and neither ran. In a simulation checked against Erlang C, strict quotas gave a p95 wait of 11 hours while
> GPUs sat idle, borrowing cut it to half an hour, and preemption to about 11 minutes at the cost of 141 GPU-hours a week
> with 30-minute checkpoints. Pack small jobs or give them MIG slices so training nodes stay whole; spreading them
> made large jobs wait five times longer.

### Fundamental

**Q1. Why does distributed training need gang scheduling?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** All-or-nothing admission.

**Strong answer.** A synchronous training job makes no progress until all its workers run, so a partly placed job
holds GPUs and does nothing. Two such jobs can each hold part of the cluster and block each other: computed for two
96-GPU jobs on 128 GPUs, each got 8 of 12 pods and all 128 GPUs were held idle. Admitting whole workloads avoids it.
Kueue's `waitForPodsReady` evicts and requeues a workload whose pods are not all ready within a timeout.

**Follow-ups.** *What does the timeout cost?* A requeued job loses its place; set it from real startup times.

</details>

**Q2. How do Kubernetes pods request GPUs?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The basic mechanism.

**Strong answer.** A device plugin advertises an extended resource such as `nvidia.com/gpu`. Pods request whole units
in `limits`: requests, if given, must equal limits, and a request alone is not allowed. There is no overcommit. Sharing
one physical GPU needs time-slicing (replicas without memory or fault isolation) or MIG (isolated hardware partitions
on supported GPUs).

**Follow-ups.** *Fractional GPUs?* Only through those sharing modes.

</details>

### Senior

**Q3. Strict per-team quotas or borrowing?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Fairness against utilisation, with numbers.

**Strong answer.** Borrowing within a cohort, with preemption to reclaim. In a simulation of four bursty teams on 128
GPUs, strict quotas allocated 66% with a p95 wait of 11 hours. Borrowing allocated 71% with a p95 of half an hour.
Preemption of borrowed jobs cut the p95 to about 11 minutes but lost 141 GPU-hours a week with 30-minute checkpoints, 355
without. So borrowing plus preemption, with checkpointing as a requirement for anything that borrows.

**Follow-ups.** *Who may be preempted?* Only jobs running on borrowed quota.

</details>

**Q4. Our 32-GPU jobs never start. Why?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Starvation and fragmentation.

**Strong answer.** Two likely causes. First, smaller jobs keep starting ahead of the large one under best-effort FIFO,
so the 32 GPUs are never free at once: in the simulation, strict quotas gave 32-GPU and 16-GPU jobs a p95 of 42 hours.
Second, fragmentation: small jobs spread across nodes leave few whole nodes. Spreading raised the p95 for large jobs
from 3 to 17 hours. Fixes: pack small jobs or move them to a separate pool, and reserve capacity, use strict ordering
or schedule windows for large jobs.

**Follow-ups.** *Does preemption help?* It can make room, at a cost in lost work.

</details>

### Staff

**Q5. Design the GPU platform for 20 ML teams, from notebooks to multi-node training.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Combining admission, placement, cost and operations.

**Strong answer.** Separate pools. Interactive and small work on MIG or time-sliced GPUs, with idle reclamation.
Training on whole nodes, admitted by Kueue with per-team quotas in a cohort, borrowing, preemption only of borrowed
quota, and all-or-nothing admission. Serving on its own pool with autoscaling. Packing placement keeps nodes whole.
Checkpoints to object storage are mandatory for preemptible work. Metrics: queue time by team and job size, allocated
against busy GPU time, preemptions and lost GPU-hours, and showback per team. Size from the cluster's history, and
validate any simulation against a known model before trusting it, as I did against Erlang C.

**Follow-ups.** *Cloud or owned?* Owned for steady base load, cloud for bursts if capacity is obtainable.

</details>

## One-screen cheat sheet

| | |
|---|---|
| GPUs in Kubernetes | extended resource, whole units in limits (requests = limits), no overcommit |
| Sharing | time-slicing (no memory or fault isolation) · MIG (isolated partitions, supported GPUs) |
| Kueue | ClusterQueue quotas, cohort borrowing, preemption to reclaim, all-or-nothing (`waitForPodsReady`) |
| Gang (computed) | two 96-GPU jobs pod by pod: 8 of 12 each, 128 GPUs held, no progress |
| Quotas (simulated) | strict p95 11 h · borrow 0.5 h · + preemption 0.19 h, 141 (30-min ckpts) or 355 GPU-h lost a week |
| Placement (simulated) | spreading small jobs: 16+ GPU jobs p95 3.1 -> 17.2 h |

## Self-check

1. Why can two gang jobs leave a full cluster doing nothing?
2. What does borrowing fix, and what does it leave unfixed?
3. What makes preemption affordable?
4. Why do large jobs starve, and name two fixes.
5. What is the difference between time-slicing and MIG?

<details markdown="1"><summary>Answers</summary>

1. Each holds part of the GPUs it needs and waits for the rest, which the other holds; neither starts.
2. Idle quota is used by others (utilisation up, waits down); owners returning from a quiet period wait for borrowers
   unless preemption reclaims.
3. Checkpoints: work since the last checkpoint is lost (141 against 355 GPU-hours a week in the simulation).
4. Smaller jobs start ahead of them and fragment nodes; reservations or strict ordering for large jobs, packing or a
   separate pool for small ones.
5. Time-slicing shares a GPU in turns without memory or fault isolation; MIG partitions supported GPUs into isolated
   instances.

</details>

## Sources

- Kubernetes documentation: Schedule GPUs (device plugins, limits). <https://kubernetes.io/docs/tasks/manage-gpus/scheduling-gpus/>
- Kueue documentation: Cluster Queue (cohorts, borrowing, lending), Preemption, Setup All-or-nothing with ready Pods.
  <https://kueue.sigs.k8s.io/docs/concepts/cluster_queue/>, <https://kueue.sigs.k8s.io/docs/concepts/preemption/>,
  <https://kueue.sigs.k8s.io/docs/tasks/manage/setup_wait_for_pods_ready/>
- NVIDIA GPU Operator documentation: Time-Slicing GPUs in Kubernetes (and MIG).
  <https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/gpu-sharing.html>
- Handbook: [K3](03-cicd-platform.md) (validating a simulation against Erlang C), [K1](01-multi-tenant-kubernetes.md),
  [C6](../03-kubernetes/06-scheduler.md), [D10](../04-cloud/10-resilience.md).
- Lab: `labs/21-system-design/run-k6.sh` and `k6sim.py`; runs 2 and 3.
