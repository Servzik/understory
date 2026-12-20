# H20 One worker stops: hangs, diagnosis and checkpoint recovery

**Reading time:** 35 minutes · **Priority:** P2 · **Last verified:** 2026-12-20
**Prerequisites:** [H19](19-distributed-training.md) (collectives, DDP, `torchrun`); [H9](09-storage-networking-training.md)
(checkpoint cost and interval); [H10](10-gpu-failures-remediation.md) (Xids, draining a node).

**Progress**

- [ ] I can explain why seven workers hang when the eighth stops, and how long they wait
- [ ] I can tell a crashed, a frozen and a stuck worker apart from outside
- [ ] I can work through "one of eight workers stopped responding" in order, aloud
- [ ] I can say what a checkpoint must contain, and how it must be written
- [ ] I ran the lab and can explain every PASS line

## Why this exists

"One of eight workers stopped responding and the other seven are hanging. What do you do?" is a favourite question
for SRE roles near training clusters. It is a good one because the obvious evidence misleads: the seven healthy workers log the
errors, every GPU may look busy, and no process has died. This chapter breaks a real eight-worker job in six ways and
measures who notices, how long it takes, and what is lost.

The workers are CPU processes using gloo, one for each imaginary GPU, and a step is 50 ms of mostly padding. The signals, timeouts,
restarts and checkpoint files are real. The process group timeout is set to 15 seconds; PyTorch's defaults are 10 minutes
for NCCL and 30 for other backends. NCCL and GPU behaviour is from documentation here and is labelled so. Lab:
`labs/24-gpu/run-h20.sh`, runs 1 and 2 of the final script on 2026-12-20, 17/17 checks each.

## Mental model

```text
                     process gone?   heartbeat?   in the collective?   who notices on their own
 crashed (SIGKILL)   yes             stops        no                   peers (connection closed) and torchrun, at once
 frozen  (SIGSTOP)   no              stops        no                   nobody, until the collective times out
 stuck   (blocked)   no              continues    no                   nobody, until the collective times out
 victims (other 7)   no              continues    YES, waiting         they will log the error

 recovery = notice  ->  clear away ALL old workers  ->  start again  ->  restore the newest VALID checkpoint  ->  repeat steps
```

The worker that is not in the collective is the suspect. The ones that complain are not.

## How it actually works

### Who notices, and when (measured)

Rank 3 fails at step 70. The last checkpoint was at step 60. Seconds are counted from the fault:

| Failure | First survivor fails | New workers start | Training again | Steps repeated |
|---|---|---|---|---|
| Crash (SIGKILL) | 0.0 s | 0.3 / 0.2 s | 2.5 / 3.1 s | 10 |
| Frozen (SIGSTOP) | 15.0 s | 45.9 / 46.1 s | 48.6 / 48.8 s | 10 |
| Frozen, `--shutdown-timeout 5` | 15.0 s | 45.8 / 46.0 s | 47.9 / 48.7 s | 10 |
| Frozen, with a watchdog | 5.2 / 5.1 s | 5.5 / 5.6 s | 8.3 / 7.6 s | 10 |
| Stuck, with a watchdog | 5.2 s | 5.6 s | 8.2 s | 10 |

(measured, runs 1 / 2 where they differ)

- **Crash.** The kernel closes the dead process's connections, so its neighbours failed at once with `Connection reset by peer`.
  `torchrun` saw the exit and stopped the rest. This is the easy case.
- **Frozen.** Nothing closed and nothing exited. All seven survivors waited the full 15 seconds, then failed with `Timed out waiting
  15000ms for recv operation to complete`. With NCCL's default timeout, it would have been ten minutes.
- **The surprise was the next 30 seconds.** `torchrun` sends SIGTERM to the workers before restarting, and a frozen process
  cannot act on it. `torchrun` waits 30 seconds before SIGKILL. There is a `--shutdown-timeout` option, and setting it to 5
  changed nothing: in PyTorch 2.15.0, the restart path calls the shutdown without passing the option on (read in the source,
  `local_elastic_agent.py`; measured).
- **With a watchdog**, the frozen worker was named after 5 seconds and killed, which turned a hang into a crash. Everything
  after that was fast.

### Finding the culprit from outside (measured)

The lab's workers write a small heartbeat: rank, step, phase, time. A background thread refreshes it twice a second, and
the training loop updates the step and phase. This is what the watchdog saw when nothing had moved for 5 seconds:

```text
frozen worker (SIGSTOP)                          stuck worker (training thread blocked)
rank 0  step 70  allreduce  heartbeat 0.2 s old  rank 0  step 70  allreduce  heartbeat 0.1 s old
rank 3  step 70  compute    heartbeat 5.2 s old  rank 3  step 70  compute    heartbeat 0.1 s old   <- fresh!
the rest as rank 0                               the rest as rank 0
verdict: rank 3, process not running             verdict: rank 3, alive but never reached the collective
```

**A heartbeat that says only "I am alive" misses the second case.** The thread that sends it is healthy; the one that trains is
not. Put the step and the phase in the heartbeat. Then the rule is simple: the suspect is the rank that is behind the
others. If all ranks are inside the same collective, no worker is at fault and you look at the network or the
library.

For NCCL, PyTorch records the same information itself (documentation). The **flight recorder** keeps the last
collectives of each rank in memory. `TORCH_NCCL_DUMP_ON_TIMEOUT=1`, with a `TORCH_NCCL_TRACE_BUFFER_SIZE` above zero,
writes one file per rank when a timeout fires, and an analyser compares the files and reports which ranks did not
join. Meta reports using it to diagnose hangs in Llama 3 training. Its table of 419 unexpected interruptions counts seven as NCCL watchdog
timeouts of unknown cause; most were GPU, memory and host faults.

### The walkthrough: one of eight stops, seven hang (practice)

Say the order first, then the commands. Evidence disappears when the job restarts, so steps 1 to 4 come before any restart.

1. **Confirm and limit.** Is the step counter moving? One job or many? If many jobs on one rack stopped together, leave
   this list and look at the network or storage.
2. **Find the odd one out.** Step and phase per rank. Without heartbeats: `py-spy dump --pid` on each worker shows seven stacks in
   an all-reduce and one somewhere else.
3. **Look at that worker's process.** Gone: exit code and reason (137 is SIGKILL, often out of memory). State `T` in `ps`: stopped.
   State `D`: waiting for the kernel, typically storage or a driver. Running: what does its stack say?
4. **Look at its node and GPU.** `journalctl -k | grep "NVRM: Xid"`, `nvidia-smi`, throttling, ECC counters, disk and memory (H10).
5. **If every rank is in the collective**: network and NCCL. Link state and errors, a bus-bandwidth test between suspects (H9).
6. **Check storage and the checkpoint.** Was a save in progress? Is the newest checkpoint complete and valid?
7. **Decide.** Known bad node: cordon it, restart on another. Unknown: keep the evidence, restart, and test the node before it takes work again.
   Same step and same error as last time: it is the code; stop and tell the owner.
8. **Afterwards.** How long until somebody noticed? Which signal would have halved that?

### Restarting: a trap in the defaults (measured)

In the first version of this lab, every restart failed. The new workers could not connect: `Gloo connectFullMesh failed ... Connection
refused`. A short script with no training in it showed the same:

| Setting, 8 workers, gloo, one node | Restarts that worked |
|---|---|
| `torchrun --standalone --max-restarts 1`, defaults | **0 of 10** |
| The script adds the restart count as a prefix to its store's keys | 10 of 10 |
| `TORCH_DISABLE_SHARE_RDZV_TCP_STORE=1` | 10 of 10 |

(measured in both runs, PyTorch 2.15.0)

The workers publish their addresses in a key-value store that the agent hosts. With the defaults, the second attempt received the same store
port as the first, and tried to connect to ports on which nobody listened any more. That suggests addresses left over from the dead attempt, and
both changes that separate the attempts cure it. The lab shows the symptom and the cure. It does not show whether NCCL, several
nodes or other versions behave the same, and a search on 2026-12-20 found no matching report. The lesson is general: **a
restart setting that has never been exercised is a guess.** Kill a worker in your own setup and watch it come back.

### What a checkpoint must contain (measured)

Each job below was killed at step 70, restored from step 60 and trained to step 120. The weights were compared with a run
that was never interrupted:

| Restored | Largest difference in any weight (largest weight 0.25) |
|---|---|
| Weights and optimiser state | 0.00000003 |
| Weights only | 0.054 |

Both jobs finished without an error. The second is simply a different model: Adam's running averages restarted from zero. So save the
weights, the optimiser state, the step, and the position in the data. The lab makes each batch from the step and rank, so it resumes at the
right place by design. Real data loaders must save their position, or the job sees some data twice and some never.

The first row is not exactly zero, and the reason is worth knowing. DDP rearranges its gradient buckets after the first step, so the first
step after a restart adds numbers in another order, and floating-point addition depends on order. With one
throwaway step before the restore, the result was identical bit for bit (measured). You rarely need that. You do need to know that a
difference of 3e-8 is rounding and 0.05 is a bug.

### How a checkpoint must be written (measured)

Rank 0 was killed halfway through writing the checkpoint for step 80:

| Method | Result |
|---|---|
| Write to a temporary name, flush, rename, then write a checksum | Restarted from step 60 and finished; 20 steps repeated |
| Write straight to the final name | Never trained again; all three restarts failed on the same broken file |

The second is the worst kind of failure: the recovery path itself crashes, again and again. In another drill the newest checkpoint was cut in half after it had been written
properly. The checksum rejected it and training resumed from the one before. Two rules: **the name appears only when the content is complete**, and
**restore the newest valid checkpoint, not the newest**. One rank chooses and tells the others, so that two ranks
can never restore different steps.

### When restarting is wrong (measured)

A bug that raised an error at step 70 on every attempt used up all three restarts. Each restart repeated steps 60 to 70 and failed at the same place.
On 512 GPUs this is expensive. A recovery controller should compare the step and the error with the last attempt, and stop after the second
match. [L12](../12-coding-rounds/12-reliability-exercises.md) builds one.

## Hands-on

```bash
bash labs/24-gpu/run-h20.sh   # Docker and the PyTorch image, no GPU; about 7 minutes
```

Exercises:

1. Freeze rank 0 instead of rank 3 (`FAULT_RANK=0`). Rank 0 also writes the checkpoints and hosts the store. What changes?
2. Set `PG_TIMEOUT=3`, then make a checkpoint take 5 seconds. What does the job do now?
3. Let the watchdog report without acting (`WATCH=1` without `KILL=1`). Who recovers the job, and when?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Seven ranks time out, one is silent | The silent one never joined | Its step, phase and stack |
| Heartbeats fine, no progress | Training thread blocked, heartbeat thread not | Put the step and phase in the heartbeat |
| Restart takes 30 s longer than expected | SIGTERM to a process that cannot react | SIGKILL the named worker first |
| Restarted workers cannot connect | Addresses from the old attempt (lab: gloo, one node) | Separate the attempts; test it |
| Every restart fails at once | Broken checkpoint | Temporary name, rename, checksum; fall back |
| Fails at the same step each time | Bug or bad data | Stop restarting; tell the owner |
| Loss jumps after a restore | Optimiser state or data position missing | Compare with an uninterrupted run |
| The job dies during each checkpoint | Timeout shorter than the save | Raise it, or save asynchronously (H9) |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Rely on the collective timeout | Nothing to build | 10 minutes of all GPUs per hang by default |
| Lower the timeout | Simple and faster | Kills jobs in legitimate pauses |
| Watchdog on step and phase | Fast, names the culprit | One more component, which must be right |
| Watchdog that kills | Recovery without a person | A false alarm stops a healthy job: limit it |
| Restart in place (`torchrun`) | No rescheduling | Same node, perhaps the bad one |
| Replace the pod | Can avoid the node | Queueing and start-up time |

## Production and senior notes

- **Choose the stall limit from data**: longer than the longest normal pause, which is usually a checkpoint or an evaluation.
- **Capture before you kill**: stacks of all ranks, the flight recorder, kernel log, `nvidia-smi -q`. Automate it, because at 3 a.m.
  nobody remembers.
- **Count recovery in phases**: notice, clear away, start, restore, repeat. In the lab the timeout and the wait for SIGTERM were most of it, and
  neither shows up in a dashboard called "restarts".
- **Run the drill on purpose**, every month, on a real job: kill, freeze, and damage a checkpoint.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "The rank with the error is broken." | Seven healthy ranks logged errors; the frozen one logged nothing (measured). |
| "A heartbeat proves the worker is fine." | A stuck worker kept a fresh one (measured). |
| "`--max-restarts` means recovery works." | 0 of 10 restarts worked with the defaults here (measured). |
| "It resumed without errors, so it resumed correctly." | Weights-only resumed cleanly and trained a different model (measured). |
| "Use the latest checkpoint." | Use the latest valid one. |

## Interview section

### Say it out loud (about 60 seconds)

> In synchronous training all workers meet in an all-reduce every step, so if one doesn't arrive, the other seven wait. They're
> the ones that log a timeout, ten minutes later by default with NCCL. So I don't trust the errors. I look for the rank that
> is not in the collective: step and phase per rank, or stack dumps. Then that worker: is the process gone, stopped or stuck? Then its node:
> Xids, memory, disk. If all ranks are in the collective, I look at the network instead. I save stacks and
> the flight recorder before restarting. Then I cordon the node if it's at fault, and restart from the newest valid checkpoint.
> I've tried this with eight CPU workers. A killed worker was noticed at once. A frozen one took 15 seconds of timeout plus 30 more
> because SIGTERM doesn't work on a frozen process. A watchdog that read the step and phase found it in five.

### Fundamental

**Q1. Why do all workers stop when one does?** Every step ends in a collective operation, which completes only when every
rank has joined.

**Q2. What must a checkpoint contain?** Weights, optimiser state, the step, and the position in the data (and the random state if the
training uses it).

### Senior

**Q3. One of eight workers stopped responding, and the other seven hang. Walk me through it.** Use the eight steps above. Give the order and the
reason for it: confirm, find the odd rank, its process, its node, the network if all are waiting, the checkpoint, then decide.

**Q4. The restarted job fails immediately, three times. What do you check?** Whether each attempt fails in the same place. At the
restore: is the newest checkpoint complete? While connecting: are addresses from the old attempt still there, or is an old process still alive on the port?
At the same training step: it is the code or the data, so stop restarting.

**Q5. How do you set the collective timeout?** Above the longest legitimate pause, measured, with a margin, and different by job class. Then
add a progress watchdog, so that the timeout is the last resort and not the detector.

### Staff

**Q6. Design automatic recovery for a 2,000-GPU training fleet.** [K11](../11-system-design/11-reliable-distributed-training.md) works it
in full. The outline: heartbeats with step and phase; a watchdog that names a rank and captures evidence; a controller that
tells infrastructure faults from repeating errors, excludes nodes, and restarts from the newest valid checkpoint; limits on how often it may act; and
recovery time reported by phase. Start with the drill: if you cannot yet recover by hand, do not automate it.

## One-screen cheat sheet

| | |
|---|---|
| Suspect | the rank not in the collective; the victims log the errors |
| Crash / frozen / stuck | noticed at once / after the timeout / after the timeout, with a fresh heartbeat |
| Defaults | NCCL 10 min, others 30 min; SIGTERM wait 30 s |
| Heartbeat | rank, step, phase, time |
| NCCL evidence | flight recorder: `TORCH_NCCL_TRACE_BUFFER_SIZE`, `TORCH_NCCL_DUMP_ON_TIMEOUT` |
| Process state | `T` stopped, `D` waiting in the kernel, 137 = SIGKILL |
| Checkpoint | weights + optimiser + step + data position |
| Writing | temporary name → flush → rename → checksum |
| Restoring | newest valid; one rank chooses |
| Stop | same step, same error, twice |

## Self-check

1. Why did `torchrun` do nothing while rank 3 was frozen?
2. What did the watchdog use to find the stuck worker, whose heartbeat was fresh?
3. A restored job's weights differ from an uninterrupted run by 3e-8. Is something missing from the checkpoint?
4. Why is a half-written checkpoint under its final name worse than no checkpoint?

<details markdown="1"><summary>Answers</summary>

1. It watches for processes that exit. A frozen process still exists.
2. Step and phase: seven ranks were in the all-reduce of step 70 and rank 3 was still computing.
3. Probably not. Differences of that size come from the order of floating-point additions. A missing optimiser state gave 0.054.
4. Without one, the job starts again from step 0 and finishes. With a broken one, every restart fails.

</details>

## Sources

- PyTorch 2.15: torchrun (failure modes, options) and the source of its agent in the lab's image.
  <https://docs.pytorch.org/docs/2.15/elastic/run.html>
- PyTorch 2.15: ProcessGroupNCCL environment variables; `init_process_group` timeouts.
  <https://docs.pytorch.org/docs/2.15/torch_nccl_environment_variables.html>,
  <https://docs.pytorch.org/docs/2.15/distributed.html>
- PyTorch: Flight Recorder tutorial. <https://docs.pytorch.org/tutorials/unstable/flight_recorder_tutorial.html>
- Meta: The Llama 3 Herd of Models, section 3.3.4 and Table 5. <https://arxiv.org/abs/2407.21783>
- Handbook lab: `labs/24-gpu/run-h20.sh`, `h20_train.py`, `h20_drill.py` and `h20_store.py`, 2026-12-20 (PyTorch 2.15.0, gloo,
  eight CPU processes in one container).
