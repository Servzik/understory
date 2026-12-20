# L12 Reliability exercises: latency, host and worker health, failed ranks, recovery

**Reading time:** 30 minutes · **Priority:** P1 · **Last verified:** 2026-12-20
**Prerequisites:** [L8](08-scheduler-retries.md) (health checks with hysteresis, backoff);
[H20](../08-ai-gpu-infra/20-worker-failure-recovery.md) for where the last two exercises come from.

**Progress**

- [ ] I can write a latency detector and defend median and MAD against mean and standard deviation
- [ ] I can compute CPU and memory use from `/proc` and say which fields I count
- [ ] I can monitor many workers at once and report changes, not states
- [ ] I can find the worker that is holding up a distributed job from heartbeats alone
- [ ] I can write a recovery controller that knows when to stop restarting

## Why this exists

SRE coding rounds for AI infrastructure rarely ask for a balanced tree. They ask for a small piece of an on-call tool:
detect something unusual, decide whether a machine is ill, find the broken worker, restart a job sensibly. The code is
short. The marks are in the judgement: what counts as a failure, how long to wait, and what the tool must never do.

All five solutions use only the standard library and are tested. Clocks, file reads and probes are passed in as
arguments, so the tests are exact and take no real time.

## How it actually works

```python
--8<-- "labs/22-coding/py/reliability.py"
```

### 1. Unusual latency

**Clarify.** One stream or many? Is slow the only problem, or fast too? How quickly must it fire, and how many false
alarms are acceptable?

**Approach.** Keep the last 60 normal samples. The limit is the median plus five estimated standard deviations, where the
estimate is 1.4826 × the median absolute deviation (MAD). Alert after three unusual samples in a row. Each sample costs
O(window), because it is inserted into a sorted list.

**Why not mean and standard deviation?** The outliers you want to find are in the data you measure with. In the test, ten
samples of 400 ms among sixty push "mean plus three standard deviations" above 400, so the detector calls them normal. The
median barely moves.

**The trap.** If slow samples join the baseline, an hour-long incident becomes the new normal and the alert clears itself.
The solution leaves them out, but then a permanent change, such as a new release that does more work, would alert for
ever. So after 300 in a row it accepts the new level. Say this trade-off aloud.

**What you would do in production.** Alert on an SLO and its burn rate (G2), not on "unusual". A detector like this is for
finding which of 500 backends differs from its peers.

### 2. CPU and memory monitor

**Clarify.** Whole host or a container? In a container, read the cgroup's files instead (A4).

**Approach.** `/proc/stat` holds counters since boot, so CPU use is the difference between two reads. The first read gives no
answer, and returning zero for it would be a lie. Memory uses `MemAvailable`, not `MemFree`, because the page cache can be
given back.

**Edge cases the tests cover.** Two reads with no time between them would divide by zero. Guest time is already counted in
user time, so adding it counts it twice. One busy sample is not an alert; three in a row are.

### 3. Worker health monitor

**Clarify.** How many workers, how often, and what does healthy mean: the process answers, or it does useful work?

**Approach.** A fixed pool of threads probes everybody at the same time, so one slow worker does not delay the others. Each
worker has L8's `HealthState`, which needs three failures to go down and two successes to come back. The function returns
only **changes**: a monitor that reports 500 healthy workers every second is noise.

**Edge cases.** A probe that raises an exception is a failure, not a crash of the monitor. The probe must honour its
timeout; a thread stuck for ever would slowly use up the pool. If every worker goes down in the same round, suspect the
monitor or its network first. The code does not do this, and saying so is worth a mark.

### 4. Which distributed worker failed?

**Clarify.** What do heartbeats carry? If only "I am alive", the question cannot be answered. H20's lab shows why: a worker
with a stuck training thread went on sending fresh heartbeats.

**Approach.** Each heartbeat carries the step and whether the worker is inside a collective. The checks go in order:

1. Ranks that never reported.
2. Ranks whose heartbeat is old: the process is frozen, dead or cut off.
3. If nothing has moved for a while: the ranks that are **not** in the collective where the others wait.
4. If all are in the same collective: no worker is at fault. Look at the network or the library.

**The trap.** The healthy workers are the ones that log timeouts. A tool that picks the rank with the most errors
picks a victim.

### 5. Checkpoint recovery controller

**Clarify.** Who decides that a failure was infrastructure? How many restarts may the owner's bug use? Is losing work
acceptable, and how much?

**Approach.** A pure function from "the job stopped like this" to "do this". It restarts from the newest checkpoint that
passes its check. It excludes a bad node. It backs off, and progress resets the back-off. Infrastructure failures do not
use up the owner's restart budget.

**Knowing when to stop** is the point of the exercise. The same error at the same step twice is a bug, and restarting it
burns GPU hours until somebody notices. In H20's lab such a bug used all four attempts and failed at step 70 each time.

## Hands-on

```bash
bash labs/22-coding/run-l.sh                                     # every coding solution, including these
cd labs/22-coding/py && python -m unittest -k Recovery -v test_all   # one exercise
```

Exercises:

1. Extend `WorkerMonitor` to stay silent when more than half of the workers fail in the same round. Write the test first.
2. Give `LatencyAnomaly` one baseline per hour of the day. What breaks in the first week?
3. Let `RecoveryController` save its state. What must be written before the restart, and what after?

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Alert clears during a long incident | Slow samples joined the baseline | Keep them out; accept a new level only after a long run |
| CPU shows 0% just after the start | First read has nothing to compare with | Report no value |
| Whole monitor stalls | Probes run one after another, or have no timeout | A pool of threads and a timeout per probe |
| Healthy rank blamed | Tool reads errors, not positions | Compare steps and phases |
| Endless restarts | No notion of progress | Stop on the same error at the same step |
| Restart loads a broken checkpoint | Newest instead of newest valid | Check before use |

## Interview section

**Q. Write something that detects a failed worker in a 64-GPU job.** Ask what each worker can report. Propose a heartbeat
with rank, step, phase and time. Write `find_failed_workers` with the four checks in order, then test a frozen worker, a stuck
worker with a fresh heartbeat, and everybody waiting. **Follow-up**: what does it do with the answer? It reports and
captures evidence first. Killing a worker is a separate, rate-limited step.

**Q. Why is your detector better than a fixed threshold?** It may not be. A fixed threshold is easier to explain, and for one
service with an SLO it is the right tool. A relative one helps when there are many streams with different normal levels.

## Self-check

1. Why MAD and not standard deviation?
2. Why does the CPU monitor return no CPU value on its first tick?
3. A 64-rank job is stuck, and 63 ranks log a timeout. Whom do you suspect?
4. When should a recovery controller stop restarting?

<details markdown="1"><summary>Answers</summary>

1. Outliers inflate the standard deviation until they hide themselves. Half the samples must be bad before the MAD breaks.
2. The counters run since boot; use is a difference between two reads.
3. The silent one.
4. On the same error at the same step, when restarts make no progress, when infrastructure failures pass their own cap, or
   when the job is done or was cancelled.

</details>

## Sources

- Linux man-pages: proc_stat(5) and proc_meminfo(5) (fields, guest time, `MemAvailable`).
  <https://man7.org/linux/man-pages/man5/proc_stat.5.html>,
  <https://man7.org/linux/man-pages/man5/proc_meminfo.5.html>
- Handbook: [L8](08-scheduler-retries.md), [G2](../07-observability-sre/02-burn-rate-alerting.md),
  [H20](../08-ai-gpu-infra/20-worker-failure-recovery.md).
- Lab: `labs/22-coding/py/reliability.py`, tests in `labs/22-coding/py/test_all.py`.
