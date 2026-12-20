# K11 Design: distributed training that survives failures

**Reading time:** 30 minutes · **Priority:** P1 · **Last verified:** 2026-12-20
**Prerequisites:** [K0](00-method-and-rubric.md) (the method); [H19](../08-ai-gpu-infra/19-distributed-training.md) and
[H20](../08-ai-gpu-infra/20-worker-failure-recovery.md) (how jobs hang and recover, measured);
[H9](../08-ai-gpu-infra/09-storage-networking-training.md) (checkpoint cost).

**Progress**

- [ ] I can run prompt SD-31 ("training on thousands of GPUs that survives node failures") in 45 minutes
- [ ] I can estimate how often a job of a given size is interrupted
- [ ] I can choose a checkpoint interval and defend it with numbers
- [ ] I can say which investment buys the most useful time, and show why
- [ ] I ran the lab and can explain every PASS line

## Why this exists

A large training job is one program on thousands of devices, where one failure stops all of them. Failures are
normal at that size: Meta's Llama 3 paper reports 419 unexpected interruptions in 54 days on 16,384 GPUs, about one
every three hours, with more than 90% effective training time. So the design question is not how to prevent failures but how to make
each one cheap. This chapter works prompt SD-31 of the [design bank](../interview-bank/system-design.md) through K0's
structure. The lab supplies the arithmetic: where the time goes, and which fix to buy first.

## Mental model

```text
 cost of one failure  =  notice it  +  get a healthy node  +  load the checkpoint  +  repeat the lost work
                         (watchdog)    (spares)               (storage bandwidth)     (half an interval, on average)

 cost of no failure   =  the time spent saving checkpoints

 useful share  =  1  -  saving  -  failures per hour x cost of one failure
```

Failures per hour grow with the number of nodes. Everything else is yours to design.

## How it actually works

### The lab

`labs/21-system-design/run-k11.sh` simulates jobs of 240 useful hours, 40 per setting, and compares the result with the
exact formula for random failures. They agree within 0.005 in every case (runs 1 and 2 on 2026-12-20, identical,
10/10 checks; the same run covers K12). The failure rate comes from the Llama 3 paper: 419 interruptions on 2,048 nodes in
54 days is one per node every **6,335 hours** (computed, taking eight GPUs per node). The other inputs are assumptions: a save
that stops training for 60 seconds, 30% of failures as hangs, 10 minutes to notice a hang (NCCL's default timeout), 30 seconds
for a crash, 2 minutes for a replacement node and 5 minutes to restore.

### Clarify (minutes 0-5)

- **Job sizes**: one job on everything, or hundreds of small ones? The answer changes the whole design.
- **What is the goal**: finish by a date, or use the cluster well?
- **How much lost work is acceptable?** Ten minutes, an hour?
- **Who owns the training code?** Can we require a checkpoint library and a heartbeat?
- **What exists**: scheduler, storage, spare capacity?

### Numbers (minutes 5-10, computed and simulated)

```text
interruptions: one per node every 6,335 h  ->  divide by the number of nodes
   128 GPUs (16 nodes)       one every 396 h (16 days)
 1,024 GPUs (128 nodes)      one every  49 h
 8,192 GPUs (1,024 nodes)    one every 6.2 h

checkpoint interval, Young's formula: sqrt(2 x save time x time between failures)
 8,192 GPUs, 60 s save:  sqrt(2 x 60 x 22,300 s) = 1,634 s = 27 min
```

| Job | Interval | Useful | Saving | Repeated work | Down |
|---|---|---|---|---|---|
| 128 GPUs | 218 min | 99.1% | 0.5% | 0.4% | 0.1% |
| 1,024 GPUs | 77 min | 97.1% | 1.3% | 1.3% | 0.3% |
| 8,192 GPUs | 27 min | 90.3% | 3.3% | 3.7% | 2.7% |

(simulated) One percent of 8,192 GPUs is 82 GPUs working for nothing. At 128 GPUs none of this is worth much engineering:
say so.

### Interface (minutes 10-15)

A job spec names the image, the number of workers, the command, a checkpoint location and a maximum number of
restarts. The contract with the training code has three parts. It saves through our library. It resumes from whatever the library gives it. It
sends a heartbeat with rank, step and phase. A signal before a planned stop asks it to save now.

### High-level design (minutes 15-27)

```text
 user -> job API -> queue and quota (Kueue) -> admitted as a whole, or not at all
                                                    |
                        job controller  <-----------+------------------------------.
                         | starts N workers (torchrun), knows the spares            |
                         v                                                          |
   nodes:  [worker + agent] [worker + agent] ...  [spare] [spare]                   |
              |  heartbeat: rank, step, phase                                       |
              v                                                                     |
           watchdog  -- "rank 317 did not enter step 41,202" --> capture evidence --'
                                                                  then stop, replace, restart
   node health: DCGM, Xids, NCCL test  --> cordon the bad node (H10)

   checkpoints:  GPU memory -> host memory or local NVMe (fast, every few minutes)
                            -> object storage (slower, in the background, kept)
                 each one: write, verify, then mark complete; restore picks the newest complete one
```

### Deep dive 1: where the time goes, and what to buy first (simulated)

Starting from the 8,192-GPU job above:

| Change | Useful | Compared with 90.4% |
|---|---|---|
| Checkpoint every 4 hours | 69.2% | -21 points |
| No spare nodes, 1 hour for a replacement | 78.7% | -12 points |
| Checkpoint every 5 minutes | 80.4% | -10 points |
| Hangs noticed after 30 minutes | 89.1% | -1.4 points |
| Hangs noticed within 60 seconds | 91.1% | +0.6 points |
| Save stops training for 5 s, not 60 | 95.3% | +4.9 points |
| Fast save, fast hang detection, spares | 96.0% | +5.5 points |

(simulated, the first row of the table above uses other random numbers, hence 90.3% there and 90.4% here)

Three things follow:

- **The interval is free to fix and expensive to get wrong**, in both directions.
- **Faster saving helps twice.** It costs less, and it makes shorter intervals worthwhile: 8 minutes rather than 27, so
  less work is repeated after each failure. This is why asynchronous checkpoints come first.
- **Hang detection looks small here**, because 10 minutes is only part of one failure's cost. It grows with the share of hangs,
  and without any timeout a hang lasts until a person wakes up. H20's lab has the measured version.

The simple formula in the mental model is accurate to within one percentage point in all these cases except the 4-hour interval, where it
is five points too optimistic: a failure often strikes before the next checkpoint, again and again. Simple estimates are good while
losses are small.

### Deep dive 2: notice, decide, recover (measured in H20)

1. **Notice.** The launcher sees dead processes, not stuck ones. In H20's lab a killed worker was noticed at once, and
   a frozen one only when the collective timed out. A watchdog that reads the step and phase named the right rank after about 5 seconds.
2. **Keep the evidence** before restarting: stacks, flight recorder dumps, node health. A restart destroys it.
3. **Decide.** Same error at the same step twice: stop and tell the owner. Node fault: exclude the node and restart. No
   cause found: restart, and test the node afterwards.
4. **Recover.** Restart all workers from one checkpoint, chosen once and told to everyone.
5. **Test the recovery path itself.** In H20's lab, with the versions used, `torchrun`'s in-place restart failed 10 times out of 10 with the
   default settings, and 10 out of 10 succeeded with one setting changed. Nobody finds that by reading a design.

### Deep dive 3: checkpoints that can be trusted (measured in H20)

- Write under a temporary name, verify, then publish the name. In the lab, a save that was cut off under its final name left
  a job that could never start again.
- Save the optimiser state, the step and the position in the data as well as the weights. Leaving out the optimiser state gave a job that ran without
  any error and ended with different weights.
- Keep several. If a checkpoint is damaged, or if the training itself went wrong an hour ago, you need an older one.
- Two levels: frequent and near, for node failures; less frequent and far, for losing the rack or the storage.
- Size it. 8,192 GPUs saving 100 GB each is 819 TB. In 60 seconds that is 13.7 TB/s (computed), which is why the first
  level is local.

### Failure analysis (minutes 37-42)

```text
 one GPU or node           watchdog or launcher -> replace from spares -> restore; minutes
 a switch or rack          many ranks behind at once: do not cordon them one by one; restart elsewhere
 storage slow or down      saves queue up: training continues, but the age of the last checkpoint grows: alert on it
 storage down at restore   fall back to the local level; otherwise wait: do not start from step 0 without asking
 silent data corruption    no crash; loss looks odd: keep old checkpoints, test nodes, compare repeated steps
 a bug in the user's code  same step, same error: stop after the second time
 the controller itself     workers continue without it; it rebuilds its view from the cluster when it returns
 our automation            a false alarm stops 8,192 GPUs: limit restarts per hour, require evidence for a cordon
```

### Operations (minutes 42-45)

Page on: no progress for longer than the longest normal pause, the age of the last complete checkpoint, and spares running out. Review weekly:
useful share of time, split into the four costs, and interruptions by cause. Planned work, such as driver upgrades, uses
the same path: ask for a checkpoint, then stop. Rehearse a node failure every month on a real job.

## Hands-on

```bash
bash labs/21-system-design/run-k11.sh   # Python only; a few seconds
bash labs/24-gpu/run-h20.sh             # the failure drills behind deep dives 2 and 3
```

Exercises:

1. Put your own cluster's failure rate and save time into `k11sim.py`. What is your interval?
2. Spares cost GPUs. At 1,024 nodes, how many idle spares cost as much as they save?
3. Set the hang share to 100%. Which fix is now worth the most?

## How it breaks and how to debug it

| Symptom | Likely cause | First check |
|---|---|---|
| Useful share falls, no more failures than before | Saves got slower, or the interval is wrong | Save duration; interval against Young's formula |
| Each failure costs an hour | No spares; the job waits in the queue again | Time from stop to admission |
| Restart loops | Damaged checkpoint, or a bug at a fixed step | Step and error of the last three attempts |
| Long gaps with no alert | Hangs, seen only by the timeout | Watchdog on progress |
| The same node appears again and again | It returns to service without a test | Validation before uncordon (H10) |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Restart everything on any failure | Simple and correct | All GPUs wait |
| Elastic: continue with fewer workers | No wait for a replacement | Batch size or speed changes; more complex code |
| Hot spares | Minutes instead of hours | Idle GPUs (use them for work that can be evicted) |
| Local checkpoints only | Fast | Lost with the node or rack |
| In-job recovery without restarting processes | Seconds | Depends on library support; hard to test |

## Production concerns

- **Spare capacity** should run low-priority jobs that can be evicted, so that it is not idle.
- **Security**: checkpoints are the product. Encrypt them, restrict who may read them, and log access.
- **Cost**: keep every checkpoint for a day and a few for longer. Expire the rest automatically.
- **Multi-tenancy**: a storm of restarts from one team must not use all the spares. Give each team a limit.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "More checkpoints are safer." | Every 5 minutes with a 60-second save lost 10 points (simulated). |
| "Failures are rare." | One per node every 6,335 hours is one every 6 hours for 1,024 nodes. |
| "The scheduler handles failures." | It replaces pods. It does not know whether the job moves. |
| "Better hardware solves it." | Twice as reliable nodes help less than saving in 5 seconds: try it in the lab. |

## Interview section

### Say it out loud (about 60 seconds)

> I start from the failure rate. Meta reported about one unexpected interruption every three hours on 16,000 GPUs, which
> is one per node every six thousand hours or so. For a thousand nodes that's one every six hours, so failure is routine and the
> design goal is to make each one cheap. A failure costs the time to notice, to get a node, to restore, and to repeat the
> lost work. I'd use the square-root rule for the checkpoint interval, about 27 minutes here, and then make saving faster with
> asynchronous, two-level checkpoints, because that cuts both the overhead and the repeated work. In my simulation it took
> the useful share from 90 to 95%. I'd keep warm spares, since waiting an hour for a node cost 12 points. I'd add a watchdog
> on progress, because the launcher only sees dead processes. And I'd rehearse recovery, because a restart path nobody has tested usually doesn't work.

### Fundamental

**Q1. Why does job size change the design?** The time between interruptions is the node's divided by the number of nodes. At 16 nodes
it is weeks. At 1,024 it is hours, and recovery becomes part of normal operation.

### Senior

**Q2. How do you choose the checkpoint interval?** Young's formula: the square root of twice the save time multiplied by
the time between failures. Measure both. Then reduce the save time, which shortens the best interval too.

**Q3. Useful time is 79% on the largest job. What do you do?** Split the loss into four parts: saving, repeated work, noticing and waiting
for a node. Fix the largest. In the lab, 79% came from waiting an hour for replacements, and no checkpoint tuning
would have helped.

### Staff

**Q4. Leadership offers money for one improvement this quarter. How do you decide?** Show the four costs from our own data,
in GPU-hours and money, and what each option removes. I would expect faster saves or spares to win at large scale, and
nothing to be worth it below about 100 nodes. Then I would name what we will not do, and the figure that should move if we were right.

## One-screen cheat sheet

| | |
|---|---|
| Failure rate | 419 in 54 days on 16,384 GPUs = one per node every 6,335 h |
| Job rate | divide by nodes: 1,024 nodes = every 6.2 h |
| Interval | sqrt(2 × save × time between failures): 27 min there |
| Useful share | 99.1% at 128 GPUs, 97.1% at 1,024, 90.3% at 8,192 (simulated) |
| Best fix | 5 s save: +4.9 points; no spares: -12 |
| Cost of one failure | notice + node + restore + repeat |
| Checkpoint | temporary name, verify, publish; optimiser and data position too |
| Stop rule | same step, same error, twice |

## Self-check

1. A job on 256 nodes: how often is it interrupted at the rate above?
2. Why does a faster save also reduce repeated work?
3. Why not cordon every node that was behind when a rack switch failed?

<details markdown="1"><summary>Answers</summary>

1. 6,335 / 256 = about every 25 hours.
2. The best interval gets shorter, so less work sits between the last checkpoint and the failure.
3. The nodes are healthy; the switch is the cause. Cordoning them removes good capacity.

</details>

## Sources

- Meta: The Llama 3 Herd of Models, section 3.3.4 and Table 5 (interruptions, causes, effective training time, flight
  recorder). <https://arxiv.org/abs/2407.21783>
- J. W. Young: A first order approximation to the optimum checkpoint interval (1974), used as in
  [H9](../08-ai-gpu-infra/09-storage-networking-training.md).
- PyTorch 2.15: torchrun failure modes. <https://docs.pytorch.org/docs/2.15/elastic/run.html>
- Handbook labs: `labs/21-system-design/run-k11.sh` (`k11sim.py`) and `labs/24-gpu/run-h20.sh`, 2026-12-20.
