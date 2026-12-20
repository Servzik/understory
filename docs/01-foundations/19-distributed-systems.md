# A19 Distributed systems for SREs: slow or dead, leases, retries, backpressure

**Reading time:** 35 minutes · **Priority:** P1 · **Last verified:** 2026-12-20
**Prerequisites:** [A11](11-tcp.md) (TCP), [A18](18-numbers.md) (queueing). The measured deep dives are elsewhere and
linked: [C5](../03-kubernetes/05-etcd.md) (Raft and quorum) and
[G14](../07-observability-sre/14-reliability-patterns.md) (timeouts, retries, shedding).

**Progress**

- [ ] I can explain why a timeout cannot tell a slow machine from a dead one
- [ ] I can describe how a lock with a lease still lets two holders write, and how a fencing token stops it
- [ ] I can say what a quorum buys and what it costs
- [ ] I can make a retried write safe
- [ ] I can trace backpressure through a system and say where it breaks

## Why this exists

Interviewers use "distributed systems" as one topic. In practice it is one problem, met again and again: **you cannot
see the other machine, you can only wait for it**. Failure detection, leader election, retries and queues are four ways of
deciding what to do while you wait. This chapter puts them in one place. It measures three parts the rest of the
handbook does not: a frozen lock holder that wakes up, the price of impatient failure detection, and what happens to
work when nobody pushes back. Lab: `labs/26-distributed-systems/run-a19.sh`, runs 1 and 2 on 2026-12-20, 9/9 checks each.

## Mental model

```text
 question                              tool                       what it cannot do
 is the other side alive?              heartbeat + timeout        tell slow from dead
 who is in charge?                     quorum, then a lease       stop a holder that does not know it lost the lease
 may this write still happen?          fencing token              help, unless the storage checks it
 did my request happen?                retry + idempotency key    work without state on the server
 what if work arrives too fast?        bounded queue, refuse      make the work fit; it only decides who waits where
```

Read it downwards. Each line exists because the one above it is not enough.

## How it actually works

### Slow or dead? (simulated)

No message has arrived for ten seconds. The other machine may be dead, cut off, or paused. From here they look the
same. A timeout is therefore a bet, and it has two prices: detection time and false alarms.

The lab simulates 200 **healthy** workers that send a heartbeat every second for an hour. Now and then one pauses, with
a mean pause of two seconds (assumed). Every alarm below is false:

| Timeout | False alarms in one hour | Time to notice a real death |
|---|---|---|
| 1.5 s | 978 | about 1.5 s |
| 3 s | 486 | about 3 s |
| 5 s | 178 | about 5 s |
| 10 s | 17 | about 10 s |
| 20 s | 0 (the longest gap was 15.3 s) | about 20 s |

(simulated, seeded, same result in both runs)

Measure your own pauses and set the timeout beyond the longest normal one. If false alarms are cheap, such as removing one
of fifty web backends, be quick. If they are expensive, such as restarting a training job on 1,000 GPUs, be slow or
ask for a second opinion.

### Agreeing: quorum (documentation; measured in C5)

Two machines that cannot hear each other might both decide to lead: **split brain**. The standard answer is to let a
majority decide. Any two majorities of the same group share at least one member, so two conflicting decisions cannot
both pass.

| Members | Majority | Failures it survives |
|---|---|---|
| 2 | 2 | 0 |
| 3 | 2 | 1 |
| 4 | 3 | 1 |
| 5 | 3 | 2 |

Raft, used by etcd, adds a leader and an ordered log. A write counts as done when a majority has stored it. The price is
a round trip to the majority on every write, and no writes at all without one. C5's lab stopped two of three etcd members: writes
timed out, and so did normal reads, while the survivor could still give a possibly old answer from its own copy. That
is the trade usually called CAP: during a partition, a system either refuses some requests or gives answers that may be
wrong.

### The lock you lost while you slept (measured)

Most locks in infrastructure are **leases**: yours for a few seconds, renewed while you live, so that a dead holder
does not block everyone for ever. Now freeze the holder instead of killing it. The lab did this with a real etcd and
real processes. Worker A took a lock with a 3-second lease, was stopped with SIGSTOP for 8 seconds, then continued:

```text
 A locks (token 2) ── frozen ───────────────────────────────── wakes up ── writes
                         lease runs out (about 3 s)                           |
 B waits ................ B locks (token 4) ── works ── writes                |
                                                          |                   |
 store without fencing:                                   B  ──────────────>  A      the old result wins
 store with fencing:                                      B                   refused: token 2 < 4
 (measured: B had the lock 2.7 and 2.9 s after the freeze, runs 1 and 2)
```

Nothing misbehaved. A never learned that time had passed. Adding a check before the write does not help, because A can
be frozen between the check and the write. What works is a number that only grows, the **fencing token**. The lock service
hands it out with the lock, the writer sends it with the write, and the **storage** refuses anything smaller than the
largest it has seen. The lab used the etcd revision at which the lock was created.

Two practical points. If the storage cannot check a token, the lock only makes a double write unlikely. And real pauses
do happen: a virtual machine that is moved, a process under heavy memory pressure, a laptop lid.

### Did my request happen? (documentation; measured in G14 and K2)

A timeout on a write leaves three possibilities: it never arrived, it failed, or it succeeded and the answer was lost.
Retrying is right for the first two and dangerous for the third. The fix is to make a repeat harmless:

- **Naturally idempotent**: "set replicas to 5", not "add one".
- **Idempotency key**: the client sends a unique ID with the request. The server stores the ID with the result, in the same
  transaction, and answers a repeat from that record.

Retries also add load exactly when there is least room. G14 measured a retry storm that outlived its cause. The rules that
follow from it are: retry only errors that may pass, back off with jitter, limit attempts, retry in one layer, and give every
request a deadline that is passed on to the next service.

"Exactly once" delivery is then at-least-once delivery plus a receiver that ignores repeats.

### Backpressure (measured, simulated)

When work arrives faster than it is done, something must give. **Backpressure** means the slow side makes the fast
side wait. TCP has it built in. In the lab a sender wrote to a connection whose receiver never read: on loopback the kernel
took 2.7 MB, and then the sender could write no more. After the receiver read that data, the sender could write again (measured,
2,720,256 bytes in both runs).

Backpressure only works if every link passes it on. An unbounded queue breaks the chain. The lab sends 150 requests a
second to a server that can do 100, with clients that give up after two seconds (simulated):

| Queue | Answered in time | Wasted work | Refused | Longest wait |
|---|---|---|---|---|
| Unbounded | 10 a second | 90 a second | 0 | 20 s and growing |
| At most 300 | 10 a second | 90 a second | 45 a second | 3 s |
| At most 100 | **100 a second** | 0 | 48 a second | 1 s |

The unbounded queue did as much work as the short one, for clients who had already left. A limit alone is not enough:
300 requests are three seconds of work, longer than the clients' two seconds of patience. **The queue must be shorter, in
time, than the caller is willing to wait.** The length in requests is that time multiplied by the service rate.

### Clocks (documentation)

Clocks on different machines differ, and a clock can jump when it is corrected. So do not order events from two
machines by their timestamps, and do not measure a duration with the time of day. Use a monotonic clock for durations,
and a sequence number, revision or token for order. Leases survive this because each side only measures a duration on
its own clock.

## Hands-on

```bash
bash labs/26-distributed-systems/run-a19.sh   # Docker; about 30 seconds
```

Exercises:

1. Change `FREEZE` to 2 seconds. Who writes last now, and is the result wrong?
2. Make worker A check its lease just before writing. Find a moment to freeze it that still breaks the plain store.
3. In `queue`, give clients 5 seconds of patience. Which limit is now the best one?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Healthy nodes removed under load | Timeout shorter than normal pauses | Measure pauses; raise the timeout or require several misses |
| Two leaders for a moment | A lease holder was paused | Fencing token checked by the storage |
| Duplicate charges, jobs or emails | Retry after a lost answer | Idempotency key stored with the result |
| Outage continues after the cause is gone | Retry storm, or a full queue of dead requests | Retry budget; drop old requests; G14 |
| Memory grows until the process dies | Unbounded queue hides overload | Bound it; refuse early |
| High CPU and no successful responses | Working for clients who left | Pass deadlines on; check before starting work |
| Cluster refuses writes after one more failure | Quorum lost (two of three down) | C5: restore members, or recover from a snapshot |
| Even number of members | Same tolerance as one fewer, more to fail | Use 3 or 5 |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Short failure timeout | Fast failover | False alarms, flapping |
| Long failure timeout | Stable | Slow failover |
| Consensus on each write | No conflicting decisions | Latency; unavailable without a majority |
| Accept writes everywhere, merge later | Available during partitions | Conflicts to resolve (K2 measured them) |
| Lease with fencing | Safe with paused holders | Storage has to take part |
| Refuse work early | The rest succeeds | Clients must handle a refusal |

## Production and senior notes

- **Prefer not to build this.** Use the election and lease support of Kubernetes or etcd, and put effort into the part
  only you can do: checking a token or a resource version at the final write. Kubernetes does this with `resourceVersion`:
  an update from an old copy is refused with a conflict (C4).
- **Write down, for each call, who retries and for how long.** Most retry storms come from three layers that each thought they
  were the only one.
- **Watch queue time, not only queue length.** The age of the oldest item is the number to alert on.
- **Test with a pause, not only a kill.** `kill -STOP` finds bugs that `kill -9` does not. H20 uses the same trick on a
  training job.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "The health check failed, so it is dead." | It did not answer in time. It may come back and write (measured). |
| "I hold the lock, so I am alone." | You held it when you last checked. |
| "A bigger queue handles spikes better." | Beyond the clients' patience it turns all the work into waste (simulated). |
| "Four members are safer than three." | Both survive one failure. |
| "Exactly-once delivery exists if you pay for it." | It is repeats plus a receiver that ignores them. |

## Interview section

### Say it out loud (about 60 seconds)

> The basic problem is that I can't see another machine, I can only wait for it. So a timeout never tells me whether
> it's dead or slow, and I choose it by what a wrong guess costs. To avoid two machines both deciding, I let a majority decide, which
> is what etcd does with Raft. The price is that without a majority there are no writes. Locks are usually leases, and
> they have a gap. I tested it: a worker with a three-second lease was frozen for eight seconds, another worker took the
> lock and wrote, then the first one woke up and overwrote the result. The fix is a fencing token, a number that
> grows with each lock, and storage that refuses smaller ones. For requests, I retry with backoff and a limit, and I make
> writes idempotent, because a timeout doesn't tell me whether the write happened. And I bound every queue by time: if
> requests wait longer than clients do, the server is busy doing work nobody wants.

### Fundamental

**Q1. Why can't you tell a slow node from a dead one?** Both look like silence. A timeout turns silence into a decision, at
the price of sometimes being wrong.

**Q2. Why three or five members?** A majority of three is two, so it survives one failure; five survives two. Four
survives one, like three.

### Senior

**Q3. Two instances of a cron job ran at the same time, although you use a lock. How?** The first holder paused or lost
its connection for longer than the lease, so the lock passed on, and the first one continued without knowing. Check for a
gap in its logs. Pass a fencing token to whatever the job writes to, or make the job safe to run twice.

**Q4. Your service is at 100% CPU and almost every request times out, although traffic is back to normal.** It may be working through old
requests whose clients have left, while retries keep the queue full. Look at the age of requests when work starts.
Drop the old ones, bound the queue to less than the client timeout, and cut retries until it recovers (G14).

### Staff

**Q5. A team proposes its own leader election with a row in the database. What do you ask?** What happens when the leader is
paused for longer than the timeout and then continues? Which clock decides? Does every write by the leader check the term
or token in the same transaction? If the database is the only thing written to, a token column and a conditional update
may be enough, and simpler than adding etcd. If it writes to anything else, the token must reach that too.

## One-screen cheat sheet

| | |
|---|---|
| Timeout | a bet: detection time against false alarms; set it past the longest normal pause |
| Majority | n/2 + 1; 3 survives 1, 5 survives 2; no majority, no writes |
| Lease | a frozen holder wakes up and writes (measured) |
| Fencing | a growing token, checked by the storage |
| Retry | transient errors only, jitter, limit, one layer, deadline passed on |
| Write timeout | may have happened: idempotency key |
| Queue | bound in time: shorter than the client's patience (100 against 10 useful a second) |
| TCP | receiver stops reading, sender stops writing |
| Clocks | monotonic for durations, revisions for order |

## Self-check

1. In the lab, why would "check the lock before writing" not have saved the data?
2. A server does 200 requests a second and clients wait one second. What is the longest useful queue?
3. Why do four etcd members survive no more failures than three?
4. What are the three possible outcomes of a write that timed out?

<details markdown="1"><summary>Answers</summary>

1. The holder can be frozen after the check and before the write. Only the storage can decide at the moment of writing.
2. Less than 200: that is one second of work, so anything behind it is answered too late.
3. The majority of four is three, so it also stops after a second failure.
4. It never arrived, it was tried and failed, or it succeeded and the answer was lost.

</details>

## Sources

- etcd: Why etcd, lock and lease documentation; API (revisions, transactions, leases).
  <https://etcd.io/docs/v3.6/learning/why/>, <https://etcd.io/docs/v3.6/learning/api/>
- D. Ongaro, J. Ousterhout: In Search of an Understandable Consensus Algorithm (Raft). <https://raft.github.io/raft.pdf>
- M. Kleppmann: How to do distributed locking (paused holders, fencing tokens).
  <https://martin.kleppmann.com/2016/02/08/how-to-do-distributed-locking.html>
- Handbook: [C5](../03-kubernetes/05-etcd.md), [G14](../07-observability-sre/14-reliability-patterns.md),
  [K2](../11-system-design/02-multi-region-active-active.md).
- Handbook lab: `labs/26-distributed-systems/run-a19.sh`, `a19_lab.py` and `a19_worker.py`, runs 1 and 2 on 2026-12-20
  (etcd v3.7.4, Python 3.14.10).
