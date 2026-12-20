# H19 Distributed training: DDP, process groups and torchrun

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-20
**Prerequisites:** [H9](09-storage-networking-training.md) (all-reduce, NCCL, checkpoints);
[H6](06-scheduling-gpus.md) (gang scheduling).

**Progress**

- [ ] I can say what a rank, a world, a process group and a collective are
- [ ] I can explain what DDP does in the forward pass, the backward pass and the optimiser step
- [ ] I can read a `torchrun` command and say what each worker receives from it
- [ ] I can name three ways a training script hangs without any machine being broken

## Why this exists

An SRE on a training platform does not write the model, but does get paged when the job stops. The job's own rules
decide what "stopped" looks like: every worker runs the same program, and at fixed points they all wait for each other.
If you do not know where those points are, a hang looks like a network fault, a GPU fault and a storage fault at the
same time. Interviewers ask:

- What happens in one step of data-parallel training?
- What does `torchrun` do, and what does it not do?
- One worker has less data than the others. What do you see?

This chapter covers PyTorch's DistributedDataParallel (DDP), process groups and `torchrun`, with a lab that runs on any
laptop: each worker is a CPU process and the backend is gloo, not NCCL. The programming model is the same. The speeds
are not, and no figure here predicts a GPU cluster's. Failure and recovery are in [H20](20-worker-failure-recovery.md).
Lab: `labs/24-gpu/run-h19.sh`, runs 1 and 2 on 2026-12-20, 12/12 checks each.

## Mental model

```text
 torchrun (one agent per node)                 starts N workers, gives each RANK, WORLD_SIZE, MASTER_ADDR ...
   |                                           watches the processes; restarts the whole group if one exits
   v
 worker rank 0      rank 1      ...  rank 7    the same script, one GPU each, a different shard of the data
   |                  |                 |
   init_process_group: find each other through a key-value store, then connect directly
   |                  |                 |
   +---- step: forward, backward -------+      local work, no communication until gradients are ready
   +==== all-reduce the gradients ======+      a collective: nobody leaves until everybody has entered
   +---- optimiser step ----------------+      same gradients + same weights = same new weights
```

The line of `=` is the one to remember. Every hang in this chapter and the next is a worker that did not reach it, or
reached a different one.

## How it actually works

### The words (documentation)

| Term | Meaning |
|---|---|
| World size | Number of workers in the job |
| Rank | A worker's number, 0 to world size minus 1 |
| Local rank | Its number on its own node; normally also its GPU's index |
| Process group | A set of ranks that communicate together; the default group is the whole world |
| Collective | An operation every rank in the group must call: all-reduce, broadcast, barrier, all-gather |
| Backend | The library that moves the data: NCCL for GPUs, gloo for CPUs |
| Rendezvous | How the agents find each other and agree on ranks before training starts |
| Store | The key-value store in which workers publish their addresses |

### What torchrun gives each worker (documentation, measured)

`torchrun` starts an **agent** on each node. The agent takes part in the rendezvous, then starts that node's workers
with the environment they need. In the lab, `torchrun --standalone --nproc-per-node 4` gave the fourth worker:

```text
RANK=3  LOCAL_RANK=3  WORLD_SIZE=4  LOCAL_WORLD_SIZE=4  GROUP_RANK=0
MASTER_PORT=41919  TORCHELASTIC_RESTART_COUNT=0  TORCHELASTIC_MAX_RESTARTS=0
(measured, run 1; the port is chosen at random)
```

The script calls `dist.init_process_group()` with no arguments beyond the backend, because everything else is in the
environment. `--standalone` is for one node. On several nodes, you run the same command on each, with
`--nnodes`, `--rdzv-backend=c10d`, `--rdzv-endpoint` and a shared `--rdzv-id`.

What `torchrun` does **not** do matters more in operations. PyTorch's documentation says that if any workers fail, all
of them are stopped and restarted, up to `--max-restarts`; that a lost node is the job manager's problem; and that the
script must save and load its own checkpoints. The agent watches whether processes exist. It does not know whether they
make progress. H20 shows what that costs.

### What DDP does (documentation, measured)

- **At construction**, rank 0's weights are broadcast to everyone. The lab started four ranks from four different random
  weights. Their sums were 7.21, 1.80, -1.10 and -19.96 before wrapping the model, and 7.21 on all four after.
- **Forward**: local. Nothing is sent.
- **Backward**: DDP registered a hook on every parameter. When all gradients in a **bucket** are ready, DDP starts an
  all-reduce for that bucket and carries on computing, so communication overlaps with the rest of the backward pass.
  `bucket_cap_mb` sets the size. At the end it waits for every bucket, then writes the **averaged** gradients.
- **Optimiser step**: local again. The replicas stay equal because they start equal and apply equal gradients.

The averaged gradient is the gradient of the whole batch. The lab gave each of four ranks a quarter of a batch of 128
and compared the result with one process that had all 128. The largest difference was 2.2e-8, where the largest gradient
was 0.091: rounding error (measured). So four workers with 32 samples each train like one worker with 128, and the
learning rate has to suit 128.

DDP does **not** shard the data. `DistributedSampler` does, and it needs help:

```text
rank 0's samples          epoch 0              epoch 1
without set_epoch         15, 7, 4, 2, 10      15, 7, 4, 2, 10      the same order every epoch
with set_epoch(epoch)     15, 7, 4, 2, 10      3, 9, 16, 1, 10
(measured; in both cases the four shards covered the 20 samples exactly once)
```

### Process groups (documentation, measured)

The default group is everyone. Larger jobs make more: a group per pipeline stage, a group per set of tensor-parallel
GPUs, a data-parallel group across them. In the lab, four ranks split into {0, 1} and {2, 3}. An all-reduce of the rank
number gave 1 in the first group and 5 in the second, and 6 across the world.

Two rules cause hangs. Every rank must call `new_group` for **every** group, in the same order, including groups it is
not in. And within a group, every rank must issue the same collectives in the same order. For on-call work, the useful
habit is to ask *which group* is stuck: a hang in a tensor-parallel group of eight names eight suspects, not 4,096.

### Scaling, on a laptop (measured)

A fixed batch of 256 per worker, one thread each, 1.1 million parameters. "Local" is the same step with
`ddp.no_sync()`, which skips the all-reduce.

| Workers | Local step | Synchronised step | Samples per second | Against one worker |
|---|---|---|---|---|
| 1 | 16.6 / 12.1 ms | 16.1 / 13.0 ms | 15,900 / 19,700 | 1.0 |
| 2 | 18.0 / 12.8 ms | 21.4 / 15.0 ms | 24,000 / 34,100 | 1.5 / 1.7 |
| 4 | 19.9 / 14.6 ms | 28.2 / 20.2 ms | 36,300 / 50,700 | 2.3 / 2.6 |
| 8 | 25.5 / 16.6 ms | 47.2 / 26.4 ms | 43,400 / 77,500 | 2.7 / 3.9 |

(measured, runs 1 / 2, medians of 40 steps; the laptop was busier during run 1, so read the pattern, not the values)

The gap between the last two columns of milliseconds is communication and waiting. It grows with the number of workers,
and throughput grows more slowly than the number of workers does. The local step slows too, because eight processes share one
laptop's memory bandwidth. A GPU cluster has different numbers and the same two questions: how long is the step without
communication, and how much does synchronisation add?

### Three hangs with healthy machines (measured)

The process group timeout was set to 10 seconds. PyTorch's defaults are 10 minutes for NCCL and 30 minutes for the
other backends.

**1. One rank has less data.** Rank 1 had three batches and the others five. Rank 1 finished normally. The other
three stopped in step four's all-reduce, and after 10.0 seconds reported:

```text
Timed out waiting 10000ms for recv operation to complete
```

Nothing says "rank 1 ran out of data". The survivors complain, and the cause is the rank that does not. Fixes: equal shards
(`drop_last`, or the sampler's default padding), or DDP's `join()` context manager, with which every rank finished its own
batches and nothing waited (measured).

**2. Ranks call different collectives.** Three ranks called all-reduce and rank 1 called broadcast, as happens when a
branch depends on the rank or on the data. Without help, all four timed out after 10 seconds with the same line as
above. With `TORCH_DISTRIBUTED_DEBUG=DETAIL`, every rank failed at once with `Detected mismatch between collectives on
ranks`, naming both operations and the rank that differed. It checks every call before running it, so use it
to reproduce a hang, not all the time.

**3. A rank is simply elsewhere**: in a slow checkpoint write, a blocked data loader, or a `print` of a large tensor on
rank 0 only. It looks exactly like the first two from outside. H20 measures how to tell which rank it is.

### Larger models: what changes (documentation)

DDP holds a whole copy of the model on every GPU. When that does not fit, training splits the model as well:

| Method | What is split | What it adds for operations |
|---|---|---|
| FSDP (fully sharded data parallel) | Weights, gradients and optimiser state, sharded across ranks | More collectives per step; sharded checkpoints |
| Tensor parallel | Individual matrices, across GPUs with fast links | Must sit inside one NVLink domain (H6, H9) |
| Pipeline parallel | Layers, across groups of GPUs | Point-to-point traffic; one stage stalls the rest |

The failure behaviour is the same for all of them: a synchronous job moves at the speed of its slowest member and stops
when one is missing. Checkpoints stop being one file. PyTorch's Distributed Checkpoint (DCP) writes at least one file
per rank and can load a checkpoint into a different number of ranks, which is what lets a job restart smaller.

## Hands-on

```bash
bash labs/24-gpu/run-h19.sh   # Docker and the PyTorch image, no GPU; about 1 minute
```

Exercises:

1. In `h19_ddp.py`, remove the second `new_group` call on ranks 0 and 1 only. Which ranks hang, and for how long?
2. Run `scale` with `bucket_cap_mb=1`, then with 100. Does the synchronised step change?
3. Make rank 2 sleep 5 seconds before its first all-reduce, with `PG_TIMEOUT=10`. Does anything fail? What would a
   dashboard show?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Hang at the end of an epoch | Unequal numbers of batches | `drop_last`, padding, `join()` |
| Hang at start-up | A rank never joined: wrong `--nnodes`, blocked port, one node missing | Rendezvous logs; do all agents share the id and endpoint? |
| Hang after a code change | Ranks take different branches | `TORCH_DISTRIBUTED_DEBUG=DETAIL` on a small run |
| Timeout naming a healthy rank | The survivors report; the cause is silent | Find the rank that did not enter the collective (H20) |
| Loss stalls, the same order every epoch | `set_epoch` missing | Call it at each epoch |
| More workers, little more throughput | Communication, or a shared bottleneck | Compare the step with and without synchronisation |
| Accuracy drops after scaling out | The effective batch grew, the learning rate did not change | Batch = per-worker batch × world size |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| DDP | Simple, one file per checkpoint | The whole model must fit on each GPU |
| FSDP | Larger models | More communication, sharded checkpoints |
| Long process group timeout | Survives slow phases (checkpoints, compilation) | A real hang holds every GPU for that long |
| Short timeout | Hangs end quickly | Kills jobs during legitimate slow phases |
| `torchrun` | Restarts, rendezvous, standard environment | Watches processes, not progress |

## Production and senior notes

- **Log rank, host and step on every line.** `torchrun --tee 3 --log-line-prefix-template` can prefix each line with the
  host and rank. Without it, 512 workers write one unreadable stream.
- **Set the timeout on purpose.** The default of 10 minutes on 512 GPUs is 85 GPU-hours per hang (computed: 512 × 10 /
  60). Choose the longest legitimate pause plus a margin.
- **Ask for three numbers from every job**: step time, time spent waiting in collectives, and the last step completed per
  rank. They separate a slow job from a stuck one.
- **Run the launcher as the container's main process**, so that its exit code reaches Kubernetes.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "DDP splits the data." | The sampler does. DDP only averages gradients. |
| "The rank in the error is the broken one." | The ranks that waited report the error; the cause was silent (measured). |
| "torchrun notices a hung worker." | It watches processes. A live process that makes no progress is fine by it (H20). |
| "Eight workers are eight times faster." | Here they processed 2.7 and 3.9 times the samples of one (measured, two runs). |
| "A hang means a network problem." | All three hangs here happened on one healthy machine. |

## Interview section

### Say it out loud (about 60 seconds)

> In data-parallel training, every worker has a full copy of the model and its own slice of the batch. Forward and
> backward are local. As gradients become ready, DDP all-reduces them in buckets, so everyone gets the average, and then
> each worker applies the same update. I checked that four workers with a quarter of a batch each get the same gradient
> as one worker with all of it, to about 2e-8. The important part for operations is that the all-reduce is a meeting:
> nobody leaves until everybody has arrived. So if one worker has fewer batches, calls a different collective, or is stuck
> in a data loader, the others wait until the process group timeout, ten minutes by default with NCCL, and then the
> healthy ones report the error. torchrun starts the workers, gives them ranks, and restarts the whole group if a process
> exits. It doesn't notice a process that is alive and stuck, and it doesn't checkpoint for you.

### Fundamental

**Q1. What is a collective, and why does it make one slow worker everyone's problem?** An operation that every rank in a
group must call, such as all-reduce. No rank can finish until all have taken part, so every step ends when the slowest
rank arrives.

**Q2. What does `torchrun` set for each worker?** Its rank, local rank, the world size, the address and port of the
store, and the restart count. The script reads them through `init_process_group`.

### Senior

**Q3. A job hangs at the end of every epoch and then fails with a timeout on ranks 0, 2 and 3. Where do you look?** At
rank 1, the one that says nothing. Hanging at the end of an epoch suggests unequal batch counts: rank 1 ran out and the
others wait in an all-reduce it will never call. Compare the steps completed per rank. Fix the sharding, or use `join()`.

**Q4. Throughput went from 100% to 280% when a job went from one to eight workers. Is that bad?** Find the split first.
Time the step with and without gradient synchronisation. If the local step got slower too, the workers share a
bottleneck such as memory bandwidth, CPU or storage. If only the synchronised step did, it is communication or a
straggler. Then decide; the answer depends on the model and the links, not on a rule.

### Staff

**Q5. You run a training platform for 20 teams. Which parts of this do you own?** The launcher, its defaults and its
evidence. A standard entry point: `torchrun` with restarts, log prefixes, a timeout suited to the job class and a checkpoint
library. A required heartbeat that carries the rank, the step and the phase. Automatic capture on a hang, before the restart destroys it.
Teams own the model, the data and the correctness of their collectives. The platform makes the difference between the two
visible, because most arguments between them are about who caused a hang.

## One-screen cheat sheet

| | |
|---|---|
| Step | forward (local) → backward + bucketed all-reduce → optimiser (local) |
| DDP start | rank 0's weights are broadcast |
| Gradient | average over ranks = gradient of the whole batch (2.2e-8 apart, lab) |
| Data | `DistributedSampler` + `set_epoch(epoch)` |
| Timeouts | NCCL 10 min, others 30 min; set them on purpose |
| Hang, healthy machines | unequal batches, different collectives, a rank that is elsewhere |
| Find a mismatch | `TORCH_DISTRIBUTED_DEBUG=DETAIL` (checks every call) |
| `torchrun` | ranks, rendezvous, restart all on any exit; no progress check, no checkpoints |
| Logs | `--tee 3 --log-line-prefix-template '${hostname}:${rank}: '` |

## Self-check

1. Four workers each compute a gradient on 32 samples. What batch size does the optimiser see?
2. Why do the healthy ranks report the timeout?
3. What does `new_group` require of ranks that are not in the group?
4. Why can `torchrun` restart a crashed job but not a hung one?

<details markdown="1"><summary>Answers</summary>

1. 128. The all-reduce averages the four gradients, which equals the gradient of the combined batch.
2. They are the ones waiting inside the collective when the timeout expires. The rank that caused it never entered.
3. They must call it too, in the same order as everyone else.
4. A crash ends a process, which the agent watches. A hung process is still there. Something has to turn the hang into an
   exit: the process group timeout, or an external watchdog.

</details>

## Sources

- PyTorch 2.15: torchrun (failure modes, environment variables, logging); elastic quickstart and train script.
  <https://docs.pytorch.org/docs/2.15/elastic/run.html>,
  <https://docs.pytorch.org/docs/2.15/elastic/quickstart.html>,
  <https://docs.pytorch.org/docs/2.15/elastic/train_script.html>
- PyTorch 2.15: Distributed Data Parallel, design note (buckets, hooks, reducer).
  <https://docs.pytorch.org/docs/2.15/notes/ddp.html>
- PyTorch 2.15: `init_process_group` (backends, default timeouts) and `DistributedDataParallel`, read from the docstrings
  in the lab's image. <https://docs.pytorch.org/docs/2.15/distributed.html>
- PyTorch 2.15: Distributed Checkpoint. <https://docs.pytorch.org/docs/2.15/distributed.checkpoint.html>
- Handbook lab: `labs/24-gpu/run-h19.sh` and `h19_ddp.py`, runs 1 and 2 on 2026-12-20 (PyTorch 2.15.0, gloo, CPU
  processes in one container).
