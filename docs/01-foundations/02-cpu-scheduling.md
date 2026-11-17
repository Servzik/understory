# A2 CPU scheduling and load

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-17
**Prerequisites:** [A1](01-processes-signals.md) (processes, threads, states). [A18](18-numbers.md) explains why
latency grows with utilisation; this chapter is about how Linux shares CPUs and how limits change that.

**Progress**

- [ ] I can explain the difference between load average, CPU usage and CPU pressure
- [ ] I can predict what a CPU limit does to a multi-threaded service's latency
- [ ] I can explain how `nice`, cgroup `cpu.weight` and `cpu.max` interact
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

"CPU is at 40% but latency is terrible", "load average is 30 on a 32-core box, is that bad?", "we set a
CPU limit and p99 tripled", "the noisy neighbour is starving us": these are scheduling questions. The
answers depend on three different mechanisms that are easy to confuse: the scheduler's fair sharing
(weights), hard caps (quota), and what the metrics actually count. Kubernetes maps its CPU requests and
limits onto exactly these kernel knobs, which is why the same questions come up in every platform
interview.

## Mental model

Each CPU has a run queue of tasks ready to run. The scheduler picks which one runs next and for how long,
trying to give each a share proportional to its **weight**. A task that waits for something (I/O, a lock,
a timer) leaves the run queue; it is sleeping, not using CPU. Two kinds of control sit on top:

- **Weights** (`nice`, cgroup `cpu.weight`, Kubernetes CPU *requests*) only matter when CPUs are
  contended. They divide what is available, never cap it.
- **Quotas** (cgroup `cpu.max`, Kubernetes CPU *limits*) cap how much CPU time a group may use per
  period, even when the machine is idle. When a group uses up its quota it is **throttled**: its tasks
  stop running until the next period (since Linux 6.18 a task is stopped when it next returns to user
  space, so kernel work in progress finishes first).

The lab starts containers with different CPU settings on a 32-CPU Docker Desktop VM (Linux 6.18) and
measures them; every output below is from the tested run.

## How it actually works

### The scheduler and weights

Since Linux 6.6 the default scheduler is EEVDF (earliest eligible virtual deadline first), which replaced
the core of CFS (the Completely Fair Scheduler) while keeping its idea: every runnable task accumulates
"virtual runtime" more slowly the higher its weight, and the scheduler keeps tasks' virtual runtimes
close together, so CPU time ends up proportional to weight. EEVDF adds a virtual deadline per task, derived from the
time slice it asks for: a task with a shorter requested slice gets an earlier deadline and runs sooner
(custom slices can be requested since Linux 6.12). (You will still hear "CFS" for all of this, and the bandwidth
controller behind `cpu.max` is still called CFS bandwidth.)

`nice` values from −20 to 19 map to weights: 1024 at nice 0, roughly 1.25 times less per step, 110 at
nice 10. Two spinning processes pinned to one CPU, one at nice 10:

```text
    nice 0: 5.41 CPU-s (90%)   nice 10: 0.59 CPU-s (10%)
```

1024 / (1024 + 110) is 90%: exactly what was measured. With a free CPU each would have had 100%; nice
only decides who gives way under contention.

### cgroup weights: `cpu.weight` and `--cpu-shares`

Groups of processes (containers, pods, systemd services) compete the same way, by the group's
`cpu.weight` (1 to 10,000, default 100 in cgroup v2). Two containers pinned to the same CPU, both
spinning, started at the same moment:

```text
  --cpu-shares 1024 (cgroup v2 cpu.weight 100): 3.77 CPU-seconds in 6 s
  --cpu-shares 512 (cgroup v2 cpu.weight 59): 2.24 CPU-seconds in 6 s
  PASS: CPU split 1.68:1 matched the weight ratio 100:59 (1.69:1)
```

The split followed the weights. Note the conversion: `--cpu-shares` is the cgroup v1 unit (2 to 262,144,
default 1024), and the OCI runtime translates it to a v2 weight. Recent runtimes (runc 1.3.2 and later,
crun 1.23 and later) use a non-linear formula that maps 1024 to 100 and 512 to 59, as measured; older ones
used a linear formula that maps 1024 to 39 and 512 to 20. Kubernetes turns a CPU *request* into shares
(1 CPU = 1024) and leaves the conversion to the runtime, so the resulting weights depend on the runtime
version. Requests therefore guarantee a proportional share when the node is busy and cost nothing
when it is not.

### Quotas: `cpu.max` and throttling

`cpu.max` holds a quota and a period, both in microseconds: `100000 100000` means 100 ms of CPU time per
100 ms period, one CPU's worth. Docker's `--cpus 1` and a Kubernetes `limits.cpu: 1` set exactly that.
The quota is shared by all threads in the group across all CPUs.

The lab ran a 5 ms CPU task every 50 ms while three other processes in the same container spun:

```text
  --cpus 4 (enough for all four):
    cpu.max 400000 100000  burners 3: 5 ms task p50    5.0 ms  p99    5.0 ms  max    5.0 ms  (106 tasks)
    cpu.stat: periods 59, throttled 0, throttled time 0.00 s;  cpu.pressure some avg10=0.00 ...
  --cpus 1 (four runnable processes share one CPU's worth of quota per 100 ms):
    cpu.max 100000 100000  burners 3: 5 ms task p50   49.7 ms  p99   62.1 ms  max   62.1 ms  (60 tasks)
    cpu.stat: periods 59, throttled 59, throttled time 14.51 s;  cpu.pressure some avg10=25.36 ...
```

With 32 CPUs, the three spinners (and the task, while it worked) ran in parallel and used up the
100 ms quota in roughly a third of each period; then the whole container was stopped for the rest. The
container was throttled in every one of the 59 periods. The task, which needs only 5 ms of CPU, kept
waking up after the quota was spent and waited for the next refill: here that came to about 50 ms
typically (it fell into step with the 100 ms period), and in general it can be up to the rest of the
period. Note what the lab did and did not show: this container wanted more than its limit and sat at
it. The production version of the problem is worse to diagnose, because the same stalls happen to a
bursty service whose *average* use is well below its limit.

That is the classic Kubernetes CPU-limit problem: a multi-threaded service (a JVM with GC threads, a Go
program, a thread pool) with a limit of 1 or 2 CPUs on a large node bursts across many cores, exhausts
its quota early in each 100 ms period, and adds tens of milliseconds to requests, while its CPU graphs
show 50% of the limit. The evidence is in `cpu.stat` (`nr_throttled`, `throttled_usec`); the
`throttled_usec` total adds up throttled time per CPU, so it can exceed the elapsed time (14.5 s in a 6 s
run here, about 3.5 CPUs × 70 ms per period). Container metrics expose the same counters (cAdvisor's
`container_cpu_cfs_throttled_periods_total`).

What to do about it:

- **Size limits for bursts, or drop them**: many platforms set CPU requests on every pod but CPU limits
  only where a hard cap is really needed (multi-tenant isolation, billing), because requests already
  protect neighbours under contention.
- **Tell the runtime its real budget**: thread pools and GC sized for 32 CPUs inside a 2-CPU quota
  throttle themselves. Programs built with Go 1.25 or later (with that or a later `go` line in `go.mod`)
  set `GOMAXPROCS` from the cgroup CPU limit, ignore requests, and re-read the limit periodically; setting
  `GOMAXPROCS` yourself turns this off. JVMs read cgroup v2 limits since JDK 15, 11.0.16 and 8u372 (older
  ones only understood cgroup v1), and since JDK 19 (backported to 11.0.17 and 17.0.5) they ignore CPU
  weights, so requests do not change their CPU count. Other runtimes need configuration.
- **`cpu.max.burst`** (Linux 5.14) lets a group bank unused quota for short bursts; `cpu.stat` then reports
  `nr_bursts` and `burst_usec`. Kubernetes does not expose it.
- **Exclusive CPUs**: Kubernetes' static CPU manager policy gives Guaranteed pods with integer CPU
  requests dedicated cores, which removes noisy neighbours, and with `DisableCPUQuotaWithExclusiveCPUs`
  (on by default since 1.33) their quota as well. It needs a CPU reservation on the node, and the
  `full-pcpus-only` option to keep hyper-thread siblings exclusive too.

### Context switches

Three processes on one CPU: one that sleeps 1 ms in a loop, two that spin:

```text
    sleeper  : voluntary   3332   involuntary      0
    spinner A: voluntary      0   involuntary   1706
    spinner B: voluntary      0   involuntary   1713
```

A **voluntary** switch is the task giving up the CPU because it has to wait (sleep, I/O, a lock); an
**involuntary** one is the scheduler taking the CPU away because another task should run. High
involuntary counts mean CPU contention; high voluntary counts mean the task waits a lot, which is
normal for I/O-bound work but, at very high rates, a sign of lock contention or tiny I/Os. Per process
they are in `/proc/<pid>/status`; `pidstat -w` shows rates, and `vmstat`'s `cs` column the system total.

### Load average: what it counts, and where

```text
  /proc/loadavg before:                         3.10 1.85 0.81 3/669
  after 30 s of 8 spinners, inside that container: 5.03 2.43 1.04 11/681
  at the same moment, in an idle other container: 5.03 2.43 1.04 10/689
```

The three numbers are exponentially damped averages over 1, 5 and 15 minutes of the number of tasks
that are **runnable or in uninterruptible sleep (`D`)**. That second part is Linux-specific: a box with
idle CPUs but many processes stuck on a slow disk or NFS server shows a high load. The fourth field is
runnable scheduling entities (processes and threads) over all that exist. Two lessons from the lab:

- **It moves slowly.** Eight busy processes for 30 s raised the 1-minute figure by only about 2: the
  average needs about a minute to reach about 63% of a new level. It is a trend indicator, not an alarm.
- **It is not per container.** Both containers read the same host-wide value; `/proc/loadavg` is not
  namespaced. Inside a container, load average says nothing about your own workload. (LXCFS can fake a
  per-container `/proc`, but most platforms do not use it.)

Interpreting it on a host: compare with the number of CPUs. A load of 30 on 32 CPUs with no `D` tasks is
busy but, on average, not queueing (bursts and imbalance between CPUs still queue work); a load of 30 on 4 CPUs means about 26 tasks waiting at any moment.

### CPU pressure (PSI): the metric to prefer

Pressure stall information (Linux 4.20 and later) reports the share of time tasks were **waiting** for a
resource: `/proc/pressure/cpu` for the whole machine, `cpu.pressure` in each cgroup. `some` is the share
of time at least one task was runnable but not running; `full`, the share of time when *all*
non-idle tasks were stalled at once, is meaningful per cgroup (the system-wide CPU `full` line is
always 0). `avg10`, `avg60` and `avg300` are exponentially weighted averages with 10, 60 and 300 second
windows, updated every 2 seconds, and `total` is cumulative microseconds. In the lab, the throttled
container's `total` grew by about 3.5 s during the 6 s run: a task was waiting for CPU about 60% of the
time. Its `avg10` showed only 25 because a 10-second average lags in a run that short; for short events
compare `total` over time. The unthrottled container's figures were 0. (Some distributions build the
kernel with PSI disabled by default; the `psi=1` boot parameter enables it.) Unlike load average, PSI is per cgroup and measures lost time directly, which makes it
a better signal for autoscaling and alerting.

### Utilisation, saturation, and steal

- **CPU utilisation** (`top`, `mpstat`) says how busy the CPUs were; at 100% you cannot tell how much
  work is waiting.
- **Saturation**: run-queue length (`vmstat` `r`, `procs_running`), PSI, involuntary switches,
  throttling.
- **Run-queue latency**, the direct measure of waiting for a CPU: the second field of
  `/proc/<pid>/schedstat`, `perf sched latency`, or the eBPF tool `runqlat`.
- **Steal time** (`st` in `top`): time a virtual CPU was ready but the hypervisor ran someone else. High
  steal on a cloud VM means the host is oversubscribed or a burstable instance ran out of credits.
- **iowait** is not CPU work: it is idle time while I/O was outstanding, and it can drop to zero just
  because another process started using the CPU.

## Hands-on

```bash
bash labs/01-linux-internals/run-a2.sh      # about 2 minutes; reuses handbook-linux-lab:1
```

Commands to know:

```bash
cat /sys/fs/cgroup/cpu.max /sys/fs/cgroup/cpu.weight /sys/fs/cgroup/cpu.stat   # limits and throttling (inside a container)
cat /sys/fs/cgroup/cpu.pressure /proc/pressure/cpu                            # PSI: per cgroup, whole machine
vmstat 1                    # r = runnable tasks, b = blocked (D), cs = context switches, st = steal
mpstat -P ALL 1             # per-CPU utilisation, steal, iowait
pidstat -w 1                # voluntary (cswch/s) and involuntary (nvcswch/s) switches per process
top -H -p <pid>             # threads of one process
grep ctxt /proc/<pid>/status
chrt -p <pid>; taskset -cp <pid>                                               # scheduling policy, CPU affinity
```

Break-it exercises (predict first; details on the [lab page](../labs/linux-internals.md)):

1. Repeat section 1 with `--cpus 2` and with `--cpu-period 10000 --cpu-quota 10000`. Which one hurts the
   5 ms task more, and why?
2. Run section 1 with 0 burners at `--cpus 1`. Is the task ever throttled?
3. Give the two containers in section 2 different CPUs (`--cpuset-cpus 0` and `1`). What split now?
4. Put processes in `D` state without using CPU: a parent that calls `vfork()` waits in `D` until its
   child exits or execs (checked in the lab image: `if (vfork() == 0) { sleep(60); _exit(0); }` leaves
   the parent in `D` for a minute). Start eight and watch the load average while the CPUs stay idle.

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Latency spikes, CPU graph below the limit | CFS quota throttling of a multi-threaded process | `nr_throttled` rising; `throttled_usec`; cgroup `cpu.pressure` | Raise or remove the limit; size thread pools and GC to the limit; `GOMAXPROCS` |
| Service slow only when neighbours are busy | Contended CPU, weight too low (request too small) | Node CPU near 100%; PSI `some` high; involuntary switches | Raise the request; separate noisy workloads; exclusive CPUs |
| High load average, CPUs mostly idle | Tasks in `D` state (disk, NFS) | `vmstat` `b` column; `ps -eo stat` shows `D` | Fix the storage path ([A7](index.md)) |
| Load average high "inside the container" | `/proc/loadavg` is host-wide | Same value in every container | Use cgroup `cpu.stat` and `cpu.pressure` |
| VM slow, CPU not busy | Steal time | `st` in `top`/`vmstat` | Larger or non-burstable instance; move hosts |
| Thread pool sized for the node, not the limit | Runtime reads host CPU count | `nproc` shows host CPUs inside the container | Configure the runtime; use container-aware versions |
| Batch job starves interactive work | Equal weights | Both runnable on the same CPUs | `nice` the batch job, lower its `cpu.weight`, or use `SCHED_IDLE` |

## Trade-offs and alternatives

- **CPU limits or not.** Limits give hard isolation and predictable cost; they cause throttling for
  bursty or multi-threaded services even when the node is idle. Requests give proportional protection
  only under contention. Default: requests on everything; limits only where hard isolation or billing
  needs them, and then sized for bursts.
- **Shared or exclusive CPUs.** Exclusive cores (static CPU manager, `cpuset`) give the most predictable
  latency and waste capacity when the workload is idle. Default: shared, with exclusive CPUs for
  latency-critical or licence-bound workloads.
- **Longer or shorter quota period.** A shorter period spreads the quota more evenly (smaller stalls,
  more frequent) at slightly more overhead. Docker sets it per container (`--cpu-period`); Kubernetes
  only node-wide (kubelet `cpuCFSQuotaPeriod` behind a feature gate), so it is rarely changed.
- **"One CPU" is not a fixed amount of work**: with SMT, two hyper-threads share a core, and frequency
  scaling changes how much a CPU-second does.

## Production concerns

- **Alert on throttling and pressure**, not on load average: `container_cpu_cfs_throttled_periods_total`
  as a ratio of periods, cgroup `cpu.pressure`, node `/proc/pressure/cpu`.
- **Requests that reflect real use**, so scheduling and weights are meaningful; revisit with usage data
  (vertical pod autoscaler recommendations).
- **Runtime configuration**: container-aware JVM versions and flags, Go programs built with 1.25 or
  later, thread pools derived from the CPU limit.
- **cgroup v2 everywhere**: v1 `cpu.shares`, `cpu.cfs_quota_us` and `cpu.cfs_period_us` became
  `cpu.weight` and `cpu.max`; recent kubelets refuse to start on cgroup v1 by default.
- **In-place pod resize** changes `cpu.max` and `cpu.weight` of a running pod; check what your runtimes
  and metrics make of it.
- **Node headroom** for system daemons (`kube-reserved`, `system-reserved`), or the kubelet and runtime
  compete with pods.

## Common misconceptions

- **"Load average is CPU usage."** It counts runnable and `D`-state tasks, host-wide.
- **"Our CPU usage is under the limit, so the limit is not hurting us."** Throttling happens within
  100 ms periods; averages hide it.
- **"Requests reserve CPU."** They set weights; idle CPU is free for anyone, and a busy node is shared by
  weight.
- **"nice makes a process slower."** Only when it competes for a CPU.
- **"High iowait means the CPU is busy."** It is idle time with I/O outstanding.
- **"Limits protect neighbours better than requests."** Requests protect neighbours under contention;
  limits also cap you when nobody else needs the CPU.

## Interview section

### Say it out loud (about 60 seconds)

> Linux shares CPUs by weight: nice values and cgroup cpu.weight decide how contended CPU is split, and
> only under contention; in a lab, nice 10 against nice 0 got exactly 10%, and two containers with
> weights 100 and 59 split a CPU 1.68 to 1. Kubernetes requests become those weights. Limits are
> different: cpu.max is a quota per 100 ms period, and when a container uses it up, all its threads stop
> until the next period. A multi-threaded service hits that early in each period: in a lab, a 5 ms
> task in a container with three busy processes and a one-CPU limit took 50 to 62 ms, throttled in every
> period; in production the same stalls hit services whose average use is well below the limit. Load average counts runnable and D-state tasks, host-wide and slowly; I prefer
> per-cgroup throttling counters and PSI, which measure time spent waiting directly.

### Fundamental

**Q1. Load average is 12 on a 16-core machine. Is that a problem?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** knowing what load average counts.

**Strong answer.** Not by itself. Load average is the damped average number of tasks that are runnable
or in uninterruptible sleep. With 16 CPUs, 12 runnable tasks means the CPUs are busy but, on average, not
queueing.
I would check two things: whether part of it is `D`-state tasks (the `b` column in `vmstat`, `D` in
`ps`), which means a storage or NFS problem rather than CPU; and whether there is real CPU saturation,
from the run queue, PSI and involuntary context switches. Also note the 1-minute figure needs about a
minute to reflect a change, and inside a container it is the host's value, not yours.

**Follow-ups.** *Which metric would you alert on instead?* CPU pressure (PSI) and, for containers,
throttling. *What is the fourth field of /proc/loadavg?* Running over total tasks.

**Weak answer:** "Yes, anything above 1 per core is bad" or "No, it is under 16".

</details>

**Q2. What is the difference between a CPU request and a CPU limit in Kubernetes?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** mapping Kubernetes to kernel mechanisms.

**Strong answer.** A request is used by the scheduler to place the pod and becomes the cgroup's CPU
weight: under contention the pod gets CPU in proportion to its request; when the node is idle it can use
more. A limit becomes `cpu.max`, a hard quota per 100 ms period: the pod is throttled once it has used
its quota in a period, even if the node is idle. In a lab, two containers with weights 100 and 59 split
one CPU 1.68 to 1, while a one-CPU quota on a container with three busy processes throttled it in every
period and pushed a 5 ms task to 50 to 62 ms.

**Follow-ups.** *What QoS class do requests equal to limits give?* Guaranteed, if CPU and memory
requests equal limits in every container. *Why do some teams drop
CPU limits?* Throttling latency without much isolation benefit over requests.

**Weak answer:** "The request is the minimum and the limit is the maximum."

</details>

### Senior

**Q3. A Java service has a 2-CPU limit, averages 0.8 CPUs, and its p99 doubled after moving to bigger
nodes. Explain.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** throttling mechanics with many cores.

**Strong answer.** The quota is 200 ms of CPU per 100 ms period, shared by all threads. On a node with
many cores, the JVM's threads (request handlers, GC, JIT) can run on many CPUs at once and use the
200 ms in a few tens of milliseconds of wall time; then the whole container is throttled until the next
period. Average use stays well under the limit, but individual requests stall. Bigger nodes make it
worse because more threads run in parallel, and a JVM that sizes GC and pools from the host's CPU count
makes it worse still. I would confirm with `nr_throttled` and `throttled_usec` in `cpu.stat` (or the
cAdvisor throttling metrics), then raise or remove the limit, make sure the JVM reads the container's
CPU limit, and size thread pools to it. In a lab, a one-CPU limit on a container with three busy processes
throttled every period and turned a 5 ms task into 50 to 62 ms.

**Follow-ups.** *Why does average usage not show it?* Throttling happens inside 100 ms windows. *Would
`cpu.max.burst` help?* It lets the group bank unused quota for bursts, but Kubernetes does not expose it.

**Weak answer:** "Bigger nodes are slower."

</details>

**Q4. How would you protect a latency-critical service from noisy neighbours on shared nodes?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** choosing between weights, quotas and isolation.

**Strong answer.** First, accurate requests for everyone, so weights reflect real needs and the
scheduler does not overpack nodes. For the critical service, Guaranteed QoS with integer CPUs and the
static CPU manager policy gives it exclusive cores, which removes both contention and throttling;
alternatively, dedicated node pools with taints. For noisy batch neighbours, lower weights
(`nice`, `SCHED_IDLE`, the cgroup `cpu.idle` flag, low requests) rather than tight limits. Then measure: per-pod CPU pressure and
involuntary context switches show contention; throttling counters show self-inflicted stalls. Memory
bandwidth and cache contention are not solved by CPU controls and need separate nodes.

**Follow-ups.** *Why not just limit the neighbours?* Limits stall them even when CPU is free and do
nothing about cache or memory bandwidth. *What does `SCHED_IDLE` do?* Gives a task the lowest possible weight (lower
than nice 19), so it gets very little CPU when others want it; it is not a strict "only when idle".

**Weak answer:** "Set high limits on our service."

</details>

### Staff

**Q5. Write the CPU policy for a shared Kubernetes platform.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** turning scheduler mechanics into platform rules.

**Strong answer.** Every container sets a CPU request, enforced by admission policy, based on measured
usage and reviewed with recommendations. CPU limits are off by default for latency-sensitive services,
because requests already give fair sharing under contention and limits throttle bursts; limits are
required for untrusted or multi-tenant workloads and batch jobs where hard caps or cost control matter,
and then sized well above average. Runtimes are container-aware (Go programs built with 1.25 or later,
JVMs with cgroup v2 support, thread pools from the CPU limit). Latency-critical services can request Guaranteed QoS with
exclusive CPUs on node pools running the static CPU manager. Nodes reserve CPU for system daemons.
Dashboards and alerts use per-pod throttling ratios and CPU pressure, not load average. The policy is
revisited with data: throttling rate, node utilisation and cost.

**Follow-ups.** *What about quota namespaces?* ResourceQuota on requests (and limits where used) per
team. *How do you find overprovisioned requests?* Compare requests with p95 usage over weeks.

**Weak answer:** "Always set requests equal to limits."

</details>

More entries: [interview bank, Linux](../interview-bank/linux.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Scheduler | EEVDF since Linux 6.6 (replaced the CFS core); CPU time ∝ weight under contention |
| nice weights | nice 0 = 1024, nice 10 = 110; measured 90% / 10% on one CPU |
| cgroup weight | `cpu.weight` 1 to 10,000 (default 100); `--cpu-shares` 1024 → 100, 512 → 59 with runc 1.3.2+ (39 and 20 with older runtimes); measured split 1.68:1 |
| Quota | `cpu.max` "quota period" µs; `--cpus 1` = `100000 100000` |
| Throttling (measured) | 3 busy processes + task, 1-CPU quota: 5 ms task p50 49.7 ms, p99 62.1 ms; throttled 59 of 59 periods |
| Throttling evidence | `cpu.stat` `nr_throttled`, `throttled_usec`; cgroup `cpu.pressure` (`total` +3.5 s in a 6 s run) |
| Context switches | voluntary = waits; involuntary = preempted (sleeper 3,332 vs 0; spinners 0 vs about 1,700) |
| Load average | runnable + `D` tasks, damped 1/5/15 min, host-wide (same in every container) |
| PSI | `some` (any task waiting) / `full` (all waiting); avg10/60/300 are lagging averages; compare `total` |
| Run-queue latency | `/proc/PID/schedstat` field 2, `perf sched latency`, `runqlat` |
| Kubernetes | request → weight; limit → `cpu.max`; static CPU manager → exclusive cores |

```text
cat /sys/fs/cgroup/cpu.stat    cat /sys/fs/cgroup/cpu.pressure    vmstat 1    pidstat -w 1    mpstat -P ALL 1
```

## Self-check

<details markdown="1"><summary>1. Why did nice 10 get exactly 10% of the CPU?</summary>

Weights 1024 and 110: 110 / (1024 + 110) is about 10%.

</details>

<details markdown="1"><summary>2. Why did a 5 ms task take about 50 ms with `--cpus 1`?</summary>

The container's processes ran on several CPUs at once, used the 100 ms quota early in each period, and
the whole group was throttled for the rest of it; the task waited for the next refill.

</details>

<details markdown="1"><summary>3. Why is `--cpu-shares 512` a weight of 59, not 50?</summary>

The OCI runtime converts cgroup v1 shares to v2 weights; runc 1.3.2 and later use a non-linear formula
(older runtimes used a linear one that gives 20).

</details>

<details markdown="1"><summary>4. Why did both containers report the same load average?</summary>

`/proc/loadavg` is not namespaced; it is the host's value.

</details>

<details markdown="1"><summary>5. Why did the sleeper have only voluntary context switches?</summary>

It always gave up the CPU itself to sleep; it never ran long enough to be preempted.

</details>

<details markdown="1"><summary>6. Which metric shows that a container is being starved of CPU, per container?</summary>

Its cgroup `cpu.pressure` (and, if it has a limit, `nr_throttled` in `cpu.stat`).

</details>

## Sources

- Linux kernel documentation: CFS bandwidth control; EEVDF scheduler; PSI. <https://docs.kernel.org/scheduler/sched-bwc.html>
- cgroup v2 documentation (`cpu.weight`, `cpu.max`, `cpu.max.burst`, `cpu.stat`, `cpu.pressure`). <https://docs.kernel.org/admin-guide/cgroup-v2.html>
- PSI documentation. <https://docs.kernel.org/accounting/psi.html>
- `proc(5)` (`/proc/loadavg`, `/proc/<pid>/status`); `sched(7)`. <https://man7.org/linux/man-pages/man7/sched.7.html>
- Brendan Gregg, Linux Load Averages: Solving the Mystery (2017). <https://www.brendangregg.com/blog/2017-08-08/linux-load-averages.html>
- Kubernetes documentation: resource management for pods and containers; CPU management policies. <https://kubernetes.io/docs/tasks/administer-cluster/cpu-management-policies/>
- Go 1.25 release notes (container-aware `GOMAXPROCS`). <https://go.dev/doc/go1.25>
- Kubernetes blog, New cgroup v1 to v2 CPU conversion formula (2026). <https://kubernetes.io/blog/2026/01/30/new-cgroup-v1-to-v2-cpu-conversion-formula/>
- OpenJDK, cgroup v2 support (JDK-8230305). <https://bugs.openjdk.org/browse/JDK-8230305>
