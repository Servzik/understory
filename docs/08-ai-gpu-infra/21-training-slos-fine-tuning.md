# H21 Training platform SLOs, observability and LoRA fine-tuning jobs

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-20
**Prerequisites:** [G1](../07-observability-sre/01-slis-slos-error-budgets.md) (SLIs, SLOs, budgets);
[H13](13-training-vs-inference.md) (training against inference platforms); [H20](20-worker-failure-recovery.md) (how jobs fail).

**Progress**

- [ ] I can name six SLIs for a training platform and say what each one misses
- [ ] I can separate failures by who caused them, and explain why it changes the SLO
- [ ] I can trade completion reliability against scheduling latency, with a reason
- [ ] I can explain what LoRA changes for scheduling, checkpoints and serving
- [ ] I ran the lab and can explain every PASS line

## Why this exists

"What are the SLOs of a training platform?" sounds like any SLO question until you try it. Requests take seconds and jobs take
days. A job can fail because of a typo in the user's script, and that must not page you. And the number everybody
quotes first, the job success rate, mostly measures your users. This chapter defines service levels that measure the platform, and then looks
at the jobs that make up most submissions to a fine-tuning platform: LoRA.

Lab: `labs/24-gpu/run-h21.sh`, runs 1 and 2 on 2026-12-20, 9/9 checks each. The job history is **simulated**; the
LoRA figures are **measured** on a small model, on a CPU.

## Mental model

```text
 submit ──> validated ──> queued ──> running ──┬─> succeeded
   |            |            |          |      ├─> failed: the user's code        user
   API          invalid      queue      |      ├─> cancelled                      nobody
   available?   config       latency    |      └─> failed: node, network, storage platform  <- your error budget
                (user)                  |
                             interrupted -> recovered?   recovery time, work lost, checkpoint success
```

One question decides every box: **whose budget does it spend?**

## How it actually works

### The success rate that measures your users (simulated)

The lab generates 30 days of jobs on 448 nodes of 8 GPUs. Nodes fail at the rate derived from Meta's Llama 3 paper, one
interruption per node every 6,335 hours ([K11](../11-system-design/11-reliable-distributed-training.md)). The shares of user errors are
assumptions:

| How the 5,703 jobs ended | Jobs | Share |
|---|---|---|
| Succeeded | 4,416 | 77.4% |
| Failed in the user's code | 535 | 9.4% |
| Cancelled | 397 | 7.0% |
| Invalid configuration | 354 | 6.2% |
| Failed because of the platform | 1 | 0.02% |

(simulated, seeded, the same in both runs; 29 interruptions, all but one recovered)

Two SLIs from the same records:

```text
naive:     succeeded / all jobs                        = 4,416 / 5,703 = 77.4%
platform:  succeeded / (succeeded + platform failures) = 4,416 / 4,417 = 99.98%
```

If 100 users paste a broken configuration tomorrow, the first number falls and the platform has done nothing wrong. If a storage fault kills ten
jobs, the first moves by 0.2 points and nobody notices. So **count only jobs whose result was in your hands**, and show the other classes beside it.

### Classifying a failure (design guidance)

| Cause | Examples | Evidence | Budget |
|---|---|---|---|
| Invalid configuration | Unknown image, impossible GPU count, bad path | Rejected before running | User; but a rise after your release is yours |
| User code | Python exception, loss is NaN, out of GPU memory at a fixed step | Same step on every attempt, on different nodes | User |
| Cancelled | The user or an owner stopped it | API call | Nobody; watch for cancellations after long queueing |
| Preempted | A higher-priority job took the GPUs | Scheduler event | Platform policy: measure it separately |
| Infrastructure | Node lost, Xid, network, storage, image registry | Node, kernel and storage signals at the same time | Platform |
| Unknown | None of the above fits | | **Platform**, until shown otherwise |

The last row keeps you honest. If "unknown" is free, every hard case ends there. Two tests settle most arguments. Does it fail at the same step
on another node? Then it is the code. Did other jobs on that node, rack or storage system suffer at the same time? Then it is yours.

Out of memory on the host is the usual grey area. It is the user's when the job outgrew its request, and yours when a daemon on the node ate the memory.

### SLIs worth having

| SLI | Definition | What it misses |
|---|---|---|
| API availability | Valid submit, status and cancel calls answered without a server error | Accepted jobs that never start |
| Scheduling latency | From valid submission to all workers running, by priority and size | Says nothing about capacity you did not promise |
| Completion reliability | Succeeded ÷ (succeeded + platform failures) | Slow jobs |
| Interruption rate | Platform interruptions per 1,000 node-hours | Their cost |
| Recovery time | From the fault to the first new step | Work repeated |
| Checkpoint success | Completed ÷ attempted, and the age of the newest valid one | Whether it can be restored: test that |
| Goodput | Productive GPU-hours ÷ allocated GPU-hours | Who wasted the rest |

In the lab, platform interruptions were rare per job and concentrated in the large ones: 7.1% of the 16-node jobs were interrupted at least once
and fewer than 0.1% of the one-node jobs (simulated). **Always split by job size.** An average over 5,000 small jobs hides what happens to the 300 that
use most of the GPUs.

### Example objectives (design guidance, not a standard)

```text
API            99.9% of valid calls succeed, over 28 days
queue          95% of production-priority jobs up to 64 GPUs start within 15 minutes, within quota
completion     99.5% of jobs not ended by their owner finish without a platform failure
               for jobs over 128 GPUs: 98%, reported separately
recovery       95% of interruptions: training again within 15 minutes
checkpoints    the newest valid checkpoint of a running job is never older than twice its interval
```

"Within quota" matters: you cannot promise a start time for GPUs that a team was never given.

**Completion against latency.** The two pull against each other, and the platform team chooses. Testing every node before each job raises completion and
adds minutes to every start. Spare nodes speed up recovery and lengthen the queue. Waiting for one ideal
placement helps the job that gets it and delays the rest. For jobs that run for days, spend minutes at the start to avoid interruptions. For ten-minute
fine-tunes, skip the tests, start at once and retry on another node.

### Alerts (design guidance)

Burn-rate alerts (G2) suit the API, with many events a minute. They suit job completion badly: with 150 jobs a day, one failure is a large part of the budget.
For rare events, alert on direct signals instead:

- No progress for longer than the limit of the job's class (H20).
- The newest valid checkpoint is too old.
- Jobs queued within quota while GPUs are free.
- Two or more jobs failed on the same node within a day.
- Invalid submissions rise sharply: probably your own release or documentation.

Start an investigation from a dashboard in this order: completion by cause, then by size and pool, then one job's timeline with its
queue time, start, steps, checkpoints and interruptions. The job timeline is the view users need too.

### LoRA: what it is (documentation)

Fine-tuning continues the training of an existing model on new data. Full fine-tuning changes every weight. **LoRA** (low-rank
adaptation) freezes them, and adds to each chosen matrix W a product of two thin matrices, B·A, that are trained. With rank r, a 4,096 × 4,096
matrix of 16.8 million weights gets 2 × 4,096 × r new ones: 65,536 at rank 8 (computed). The paper reports results on par with
full fine-tuning on the models it tested. After training, B·A can be added into W, so serving costs nothing extra, or kept apart as a small **adapter**.

### LoRA: what it changes for the platform (measured)

A small transformer (3.2 million parameters) learned one task, then was adapted to a second, once fully and once with rank 8:

| | Full fine-tuning | LoRA, rank 8 |
|---|---|---|
| Trainable parameters | 3,200,576 | 131,072 (4.1%) |
| Gradients per step | 12.8 MB | 0.5 MB |
| Checkpoint with optimiser state | 38.5 MB | 1.6 MB |
| Time per step, runs 1 / 2 | 93.7 / 96.2 ms | 90.6 / 99.7 ms |
| Loss on the new task (10.5 before) | 0.001 | 0.003 |
| Loss on the old task (0.0006 before) | 6.8 | 7.4 |

- **Checkpoints and gradients shrink by about 24 times.** H9's problem, saving terabytes quickly, mostly disappears. So does much of the
  network traffic when the job spans several GPUs.
- **The step took the same time here.** Forward and backward still pass through the whole model. Memory for the base weights is still needed on every GPU
  too. Do not promise customers that LoRA is 24 times cheaper.
- **Both adapted models got worse at the first task.** Fine-tuning, with either method, can damage what the model knew. Keep an evaluation for old
  abilities in the pipeline.
- **Merging is only nearly exact.** The merged model's outputs differed by up to 4e-6: rounding.

For scheduling, it means many short jobs of one or a few GPUs, where start-up time is a large part of the total. Keep base models cached on
the nodes, pack small jobs together on partly used nodes to leave whole nodes free for large ones (H6), and use Kueue quotas per team (H11). Where
many customers share a base model, go further and train many adapters on one loaded copy: [K12](../11-system-design/12-fine-tuning-platform.md).

A checkpoint of an adapter is useless without its base. Store the base model's exact version or digest, the rank, the scaling and the target layers
with it.

## Hands-on

```bash
bash labs/24-gpu/run-h21.sh   # Docker and the PyTorch image, no GPU; about 2 minutes
```

Exercises:

1. Raise the share of invalid jobs from 6% to 20% in `h21_slo.py`. Which SLIs move?
2. Set `NODES` to 360. What happens to queue latency, and does completion reliability notice?
3. Run LoRA with rank 1 and rank 64. Plot loss against checkpoint size.

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Success rate falls, the platform is healthy | Users' mix changed, or an invalid template | Split by cause first |
| SLO is met, large users are angry | Average over thousands of small jobs | Split by size |
| Everything is "user error" | Classification by exit code only | Compare steps, nodes and neighbours |
| Jobs wait with free GPUs | Quota, fragmentation, topology rules | Reason the job is not admitted |
| Checkpoint SLI is 100%, the restore fails | Only the write was measured | Restore one regularly, as a test |
| Adapter gives nonsense in serving | Wrong base version | Store and check the base's digest |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Unknown counts as platform | Honest, drives diagnosis | A worse-looking SLO at first |
| Validate before queueing | Fast, clear errors | Validation rules to maintain |
| Node test before each job | Fewer interruptions | Slower starts |
| LoRA | Small checkpoints, shareable base | Some tasks may need full fine-tuning |
| Merged weights in serving | No adapter logic | One full copy per variant |

## Production and senior notes

- **Publish the classification rules.** Users accept "your code" more easily when the rule and the evidence are on the job's page.
- **Return causes, not exit codes.** `failed: worker 3 ran out of GPU memory at step 70 on three nodes` saves a support ticket.
- **Keep the event history** for longer than the pods live. Kubernetes events expire after an hour by default.
- **Watch the edge of the definition.** When completion reliability improves, check that "cancelled" and "user" did not grow.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Job success rate is the SLO." | It was 77% while the platform was at 99.98% (simulated). |
| "User failures are not our concern." | A sudden rise often follows our release. Do not budget it, but do look. |
| "LoRA makes training 24 times cheaper." | The checkpoint was 24 times smaller; a step took the same time (measured). |
| "Utilisation is the platform's main SLI." | A hung job uses 100% of its GPUs. Measure goodput. |

## Interview section

### Say it out loud (about 60 seconds)

> I'd start with what users feel: can I submit, how soon does it start, does it finish, and how much is lost when something breaks. So: API
> availability, scheduling latency by priority and size, completion reliability, recovery time, and the age of the last valid checkpoint. The important decision is the
> denominator. If I count every failed job, I measure my users' typos. In a simulation the plain success rate was 77% while
> the platform was above 99.9%. So I classify each failure as invalid input, user code, cancelled or infrastructure, and unknown counts against us.
> I split by job size, because large jobs take almost all the interruptions. There is a trade-off between completion and latency: testing
> nodes first helps a three-day job and hurts a ten-minute fine-tune, so I'd set different objectives for each class. Fine-tuning with LoRA makes
> the job mix smaller and shorter: checkpoints shrink a lot, but the base model still has to fit and run.

### Fundamental

**Q1. Which SLIs would you define for a training platform?** API availability, scheduling latency, completion reliability without user-caused failures,
interruption rate, recovery time, checkpoint success and age, and goodput.

**Q2. What is LoRA?** Fine-tuning that freezes the base model and trains small low-rank matrices beside some layers. The result is a small adapter that can be
merged or loaded next to the base.

### Senior

**Q3. Job success rate fell from 97% to 88% this week. What do you do?** Split by cause before anything else. If invalid configurations rose, look at
our last SDK, template or documentation change. If user code rose, see whether it is one team or a base image. If infrastructure rose, split by node, rack, storage and time. Tell users which it is early.

**Q4. Would you use burn-rate alerts for job completion?** Not alone. With a few hundred jobs a day, a single failure can burn a lot of budget. I would alert on
direct signals, such as no progress or an old checkpoint, and review the SLO weekly.

### Staff

**Q5. A large team wants 99.9% completion for 1,000-GPU jobs. Do you agree?** Not as stated. At one interruption per node every 6,335 hours, 125 nodes are interrupted about every two
days, so a two-week job sees several. I can offer recovery within 15 minutes and at most 30 minutes of repeated work, and completion as the result of these. That needs their
part: checkpoints through our library, and a heartbeat. Put both sides in the document.

## One-screen cheat sheet

| | |
|---|---|
| Denominator | only jobs whose result was in the platform's hands |
| Causes | invalid, user code, cancelled, preempted, infrastructure; unknown = ours |
| Example | naive 77.4%, platform 99.98% (simulated) |
| Split by | size, priority, pool |
| Two tests | same step on another node? neighbours hit at the same time? |
| Trade-off | node tests and spares: better completion, slower starts |
| Alerts | progress, checkpoint age, queued with free GPUs, repeat nodes |
| LoRA | W frozen, train B·A; 4% of parameters, checkpoint 24× smaller (lab) |
| Adapter needs | base digest, rank, scaling, target layers |

## Self-check

1. A user's job is out of GPU memory at step 70 on three different nodes. Whose budget?
2. Why is "unknown" charged to the platform?
3. Which part of a training job does LoRA not make much cheaper?

<details markdown="1"><summary>Answers</summary>

1. The user's: the same step on different nodes points to the code or its settings.
2. Otherwise hard cases are filed there and nobody works on them.
3. The forward and backward passes through the base model, and the memory for its weights.

</details>

## Sources

- E. Hu et al.: LoRA: Low-Rank Adaptation of Large Language Models. <https://arxiv.org/abs/2106.09685>
- Meta: The Llama 3 Herd of Models, section 3.3.4 (interruption counts). <https://arxiv.org/abs/2407.21783>
- Kubernetes: kube-apiserver options (`--event-ttl`, default one hour).
  <https://kubernetes.io/docs/reference/command-line-tools-reference/kube-apiserver/>
- Handbook: [G1](../07-observability-sre/01-slis-slos-error-budgets.md), [G2](../07-observability-sre/02-burn-rate-alerting.md),
  [H13](13-training-vs-inference.md). The objectives are design guidance.
- Handbook lab: `labs/24-gpu/run-h21.sh`, `h21_slo.py` and `h21_lora.py`, 2026-12-20 (PyTorch 2.15.0, CPU).
