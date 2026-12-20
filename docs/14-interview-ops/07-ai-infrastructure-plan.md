# N7 Four-week plan for AI-infrastructure SRE roles, and a portfolio project

**Reading time:** 20 minutes · **Priority:** P1 · **Last verified:** 2026-12-20
**Prerequisites:** [N5](05-gap-checklist.md) (find your gaps first); [N4](04-study-plan.md) for the general 8- and 12-week
plans.

**Progress**

- [ ] I marked the topics below that I could already explain aloud, and moved their time to my gaps
- [ ] I ran the labs marked with a star and can explain every line of their output
- [ ] I have a portfolio repository whose README says what is real and what is simulated
- [ ] I did four mock interviews, one a week

## Why this exists

Some SRE roles sit next to large training and fine-tuning platforms. Their interviews mix the usual SRE rounds with a
narrower set of questions: why is this job stuck, how does it recover, who gets the GPUs next. Four weeks is enough to
add that to a working SRE background. It is not enough to learn SRE from the start; use N4 for that.

The plan is the handbook's own design guidance. No company publishes its question list, and this is not one.

## Mental model

```text
 week 1   the host and the cluster      Linux, networking, Kubernetes internals, Python warm-up
 week 2   SRE practice                  SLOs, alerts, incidents, reliability patterns, distributed systems
 week 3   GPUs and distributed training  scheduling, DDP, failure and recovery, training SLOs       <- the new part
 week 4   putting it together            two system designs, the project, mocks, behavioural

 every day:   20-30 min flashcards · one 60-second answer aloud · one coding exercise
```

## How it actually works

### Week by week (about 15 to 20 hours a week; a star marks a lab to run)

| Week | Read | Labs | Code | Mock |
|---|---|---|---|---|
| 1 | A1 to A4, A8, A10 to A12, A17; C4 to C9, C27 | A1★, A17★, C27★ | L1 to L3, L5 | Troubleshooting |
| 2 | G1, G2, G10, G11, G13, G14; A18, A19; F8 if you deploy | G2★, G14★, A19★ | L6 to L8, L10 | Incident (G11's drill) |
| 3 | H1, H3, H6, H9 to H11, H13, H18 to H21; I9, I10 | H19★, H20★, H21★, H10 if you have a GPU | L12, all five | Deep technical: Part H |
| 4 | K0, K6, K11, K12; M1 to M3; the banks for your weakest topics | K11★; finish the project | Two L problems a day, timed | System design, then behavioural |

If you have only ten hours a week, drop in this order: I9 and I10, H1, A8, then C4 to C9 except C6. Keep H20 and G14.

### What to be able to say by the end

- "One of eight workers stopped responding and the other seven hang. Walk me through it." (H20)
- "Job success rate fell from 97% to 88%. Is it us or the users?" (H21)
- "Two teams want the last 64 GPUs." (H11, H12, K6)
- "Design training that survives a node failure every few hours." (K11)
- "Design an API where customers fine-tune models on our GPUs." (K12)
- "A retry loop made an outage worse. Explain." (G14, A19)
- "Tell me about an incident you ran." (M1, M2; your own story, with your own numbers)

### The portfolio project: a small GPU Reliability Platform

One repository that an interviewer can run in ten minutes. It should show judgement about failure rather than a long list
of tools. You can build it without a GPU.

```text
 submit a job ──> queue + quota ──> controller ──> 8 workers (CPU processes or pods) ──> checkpoints on disk
                                        ^                    | heartbeat: rank, step, phase
                                        |                    v
                         recovery decision <── failure finder ──> Prometheus metrics ──> SLO dashboard + alerts
```

| Milestone | Done when | Start from |
|---|---|---|
| 1. Job and checkpoint | Eight CPU workers train; a restart continues from the last checkpoint | `labs/24-gpu/h20_train.py` |
| 2. Failure finder | It names the frozen and the stuck worker within 10 seconds | L12 exercise 4 |
| 3. Recovery controller | It restarts from the newest valid checkpoint and stops on a repeating bug | L12 exercise 5 |
| 4. On Kubernetes | A controller runs the same job as pods on kind, admitted as a group by Kueue | L9, H11 |
| 5. Service levels | Completion, queue wait, recovery time and goodput, split by who caused the failure | H21, G2 |
| 6. Proof | A script breaks it five ways and checks each result; CI runs the script | `labs/24-gpu/run-h20.sh` |

**Write down what is simulated.** Put this in the README, near the top, and say it in the interview before you are asked:

| Part | In the project | In production |
|---|---|---|
| GPU | CPU process, or a KWOK node that reports GPUs | Real device, driver, Xids, ECC |
| Collectives | gloo over loopback | NCCL over NVLink and InfiniBand or RoCE |
| Failures | SIGKILL, SIGSTOP, a blocked thread, a cut file | Hardware, network, storage, and combinations |
| Scale | 8 workers | Thousands: rare failures become hourly ones |
| Timeouts | Seconds, chosen for a demo | Minutes, chosen from measured pauses |

That table does more for you than another feature. It shows you know where the demo stops being evidence.

**Things to leave out.** A web front end. A custom scheduler, when Kueue exists. Any claim of "production-grade". Figures you did not
measure.

### Presenting it in two minutes (template)

> I wanted to understand how training jobs fail, so I built [one sentence]. The interesting case was [a failure that
> surprised you]: I expected [X], and measured [Y]. That changed [the design decision]. It uses CPU processes in place
> of GPUs, so it says nothing about [limits]. With real hardware, the next thing I would test is [one test].

Fill it from your own runs. If you use the handbook's lab as a start, say so, and talk about what you changed.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "I need a GPU to prepare." | Hangs, restarts, queues and SLOs behave the same way on CPU processes. Speeds do not. |
| "I should learn model architecture first." | Know what a step, a batch and a checkpoint are. The role is about keeping them moving. |
| "More features make a better project." | One failure, reproduced, measured and fixed, is easier to defend. |

## Self-check

1. What should you drop first if you have half the time?
2. Why put the simulated parts at the top of the README?
3. Which lab shows a job hanging with every machine healthy?

<details markdown="1"><summary>Answers</summary>

1. The network fabric chapters (I9, I10), then H1 and A8. Keep H20 and G14.
2. It is honest, it answers the first question a good interviewer asks, and it shows you know what the demo proves.
3. H19: unequal batches, and different collectives on different ranks.

</details>

## Sources

- Handbook: [N4](04-study-plan.md), [N5](05-gap-checklist.md), [N6](06-mock-interviews.md), [H20](../08-ai-gpu-infra/20-worker-failure-recovery.md),
  [H21](../08-ai-gpu-infra/21-training-slos-fine-tuning.md), [K11](../11-system-design/11-reliable-distributed-training.md),
  [K12](../11-system-design/12-fine-tuning-platform.md), [L12](../12-coding-rounds/12-reliability-exercises.md). The plan and
  the project are design guidance, not a description of any company's process.
