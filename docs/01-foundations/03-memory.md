# A3 Memory: virtual memory, page cache and OOM

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-11-17
**Prerequisites:** [A1](01-processes-signals.md) (processes, exit code 137). cgroups in depth are in
[A4](04-cgroups-namespaces.md); this chapter covers what memory numbers mean and how the OOM killer decides.

**Progress**

- [ ] I can explain VSZ, RSS, PSS, working set and page cache, and which one a limit counts
- [ ] I can predict when the OOM killer fires and which process it kills
- [ ] I can explain why a container is OOM-killed while the node has free memory
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

Memory questions produce more confusion than any other resource: "free shows 200 MB free, are we out of
memory?", "the pod was OOMKilled but the dashboard said 60%", "RSS of all processes adds up to more than
the machine has", "the JVM uses more than its heap". Each comes from a different number measuring a
different thing. Kubernetes adds its own (working set) and makes the kernel's OOM killer part of normal
operations. Interviews probe whether you know what each number counts.

## Mental model

Every process sees a large private **virtual address space**. The kernel backs it with physical memory
in pages (usually 4 KiB) **only when a page is first touched**, by handling a **page fault**. Memory comes
in two kinds:

- **Anonymous** memory (heap, stacks): it has no file behind it, so it can only be freed by the program,
  or by swapping it out if swap exists.
- **File-backed** memory (the **page cache**: file contents the kernel keeps in RAM, including the code
  of running programs): it can be dropped and re-read from disk at any time, after writing it back if
  it was modified. The exception is tmpfs and shared memory (including `emptyDir: medium: Memory`): it
  lives in the page cache and counts as `file` in cgroup statistics, but has no disk behind it, so
  without swap it is as unreclaimable as anonymous memory.

So "used" memory is partly a reclaimable cache. A cgroup memory limit (`memory.max`, Docker `--memory`,
Kubernetes `limits.memory`) counts both kinds; when the group reaches it, the kernel first reclaims page
cache, and only when it cannot free enough does the **OOM killer** kill a process in the group.

The lab runs containers with memory limits on a Docker Desktop VM with about 15.5 GiB of RAM; every
output below is from the tested run.

## How it actually works

### Reserving is not using: overcommit and minor faults

```text
    transparent huge pages: always [madvise] never
    reserved 1024 MiB: VmSize   1063520 kB  VmRSS    9204 kB
    touched  256 MiB:  VmSize   1063520 kB  VmRSS  271736 kB  minor faults so far 65544
    touched  512 MiB:  VmSize   1063520 kB  VmRSS  533948 kB  minor faults so far 131080
    touched 1024 MiB:  VmSize   1063520 kB  VmRSS 1058236 kB  minor faults so far 262152
```

Mapping 1 GiB of private anonymous memory grew the **virtual size** (`VmSize`, `VSZ` in `ps`) by 1 GiB
but the **resident set** (`VmRSS`, RSS) not at all. Each first write to a 4 KiB page caused a **minor
fault**: the kernel found a free page, zeroed it and mapped it, without any I/O. Going from 256 to 512 MiB
touched 65,536 more pages, and the fault counter rose by exactly 65,536. (With transparent huge pages set
to `always` instead of `madvise`, as here, the kernel could have used 2 MiB pages and taken about 512
faults for the whole gigabyte.)

Linux lets programs reserve more than exists (**overcommit**), because most reservations are never fully
used. `vm.overcommit_memory` sets the policy: 0 (default) refuses only obviously impossible requests, 1
never refuses, 2 enforces a strict limit (swap plus a share of RAM). The consequence: allocation almost
never fails; running out shows up later, as the OOM killer, when pages are actually touched.

### Major faults, minor faults and readahead

A 64 MiB file read through `mmap`, first after asking the kernel to drop it from the page cache
(`POSIX_FADV_DONTNEED`, which has no effect on tmpfs), then again:

```text
  file on tmpfs (memory-backed; eviction does not apply to tmpfs):
    first read (after evict): major faults      0  minor faults   1026      1.9 ms
    second read           : major faults      0  minor faults   1025      1.8 ms
  file on a disk-backed volume:
    first read (after evict): major faults      1  minor faults    437     15.3 ms
    second read           : major faults      0  minor faults    436      1.0 ms
```

A **major fault** is one the kernel had to start I/O for. Only one was counted on the first disk read,
yet it took 15 ms instead of 1 ms. Most likely the first fault started **readahead**, which read the
following pages in large chunks, so later faults found pages already present or in flight and were
counted as minor (how a fault that waits for an in-flight page is counted depends on the kernel). The
tmpfs file never left memory, so neither read faulted to disk; tmpfs pages can cause major faults only
when they have been swapped out. The fault counts are far below 16,384 (64 MiB in 4 KiB pages) because a
read fault maps up to 64 KiB around the faulting page: about 1,000 faults on tmpfs, and fewer on the
volume, probably because its file system uses larger folios. Two lessons: major faults are the signal
that a working set no longer fits in memory (`sar -B`, `/proc/vmstat` `pgmajfault`), and a low
major-fault count does not prove that reads were fast.

### RSS, PSS and shared memory

Two processes mapping and reading the same 100 MiB file:

```text
    PID 9: Rss  111704 kB   Pss   55943 kB   (file 100 MiB mapped and read by both)
    PID 10: Rss  108744 kB   Pss   54211 kB   (file 100 MiB mapped and read by both)
```

**RSS** counts every page a process has mapped, including pages shared with others (shared libraries,
shared files, copy-on-write pages after `fork`). **PSS** (proportional set size) divides each shared page
by the number of processes sharing it, so PSS values add up correctly. Summing RSS over processes
double-counts: here about 215 MiB of RSS described about 108 MiB of memory. Use `smem`, or
`/proc/<pid>/smaps_rollup`, to get PSS. (USS, unique set size, counts only private pages: roughly what killing
the process would free, minus private file pages that stay in the page cache.)

### Page cache inside a memory limit

A container limited to 128 MiB read a 512 MiB file:

```text
    read 512 MiB with memory.max = 128 MiB
    memory.current 126 MiB; file (page cache) 114 MiB; anon 11 MiB
    pages scanned / reclaimed while reading (pgscan/pgsteal): 132866 / 132608
    memory.events: low 0, high 0, max 702, oom 0, oom_kill 0, oom_group_kill 0
```

The cgroup's usage (`memory.current`) sat at its limit, almost all of it page cache. The `max` counter
in `memory.events` (702) counts the times usage was about to go over the limit and reclaim ran; about
130,000 pages were scanned and reclaimed, and the OOM killer was never needed. Page cache is charged to
the cgroup that first brought it into memory: here the same container both wrote and read the file, but
cache shared between containers is charged to whichever touched it first. So:

- **A container near its memory limit is not necessarily in trouble**: its page cache fills whatever
  room there is and is reclaimed on demand.
- **Monitoring `memory.current` (or `container_memory_usage_bytes`) alone is misleading.** Kubernetes and
  cAdvisor use the **working set**: usage minus inactive file cache, an estimate of memory that cannot
  easily be reclaimed. The kubelet's eviction decisions and `kubectl top` use it.
- Reclaim is not free: a workload that keeps re-reading data larger than its limit pays for disk reads
  each time. `memory.pressure` (PSI) shows the time lost.

### The OOM killer

When a cgroup reaches `memory.max` and reclaim cannot free enough (anonymous memory without swap
cannot be reclaimed), the kernel's OOM killer kills a process in that cgroup:

```text
  container state: exit=137 OOMKilled=true
```

The process received SIGKILL (exit 137, [A1](01-processes-signals.md)), and the runtime recorded
`OOMKilled`. That is why a container can be OOM-killed while the node has gigabytes free: the limit is
the container's, not the machine's. The same happens with no limit if the whole machine runs out (a
**global** OOM), and then the victim can be any process on the host.

**Which process?** The kernel gives each candidate a "badness": its resident pages, swap and page
tables, plus `oom_score_adj` (−1000 to 1000) scaled to the memory the decision is about. In a cgroup OOM
that is the cgroup's limit, so 1000 adds the equivalent of the whole limit, and −1000 means never kill.
It kills the highest. In a cgroup limited to 300 MiB holding a 140 MiB and a 100 MiB process, a third process
asked for 110 MiB more:

```text
  big 7 score 671 small 8 score 670 adj 0
  7 killed
  8 alive
  oom_kill 1
  big 7 score 671 small 8 score 1336 adj 1000
  7 alive
  8 killed
  oom_kill 1
```

With equal adjustments the largest process died. With `oom_score_adj` 1000 on the 100 MiB process, its
badness grew by the equivalent of the 300 MiB limit, so the killer chose it instead, which freed enough
and saved the larger. The printed `oom_score` values need decoding: `/proc/<pid>/oom_score` is a rescaled
figure for a *global* OOM, (1000 + badness × 1000 / (RAM + swap)) × 2/3, from 0 to 2000, so a process
using almost no memory scores about 666. On a 16 GB machine 140 MiB and 100 MiB differ by one point (671
against 670), and an adjustment of 1000 adds the whole of RAM plus swap (1336). Kubernetes sets
`oom_score_adj` by QoS class (Guaranteed −997, BestEffort 1000, Burstable in between, by request size) so
that under node-wide pressure BestEffort pods die first, and since 1.28 on cgroup v2 sets
`memory.oom.group` so that an OOM kills the whole container rather than one process in it (the kubelet
option `singleProcessOOMKill` restores the old behaviour).

### `free` inside a container

```text
  free -m total: 15841 MiB   memory.max: 128 MiB
```

`free`, `top` and `/proc/meminfo` show the host, not the container (unless the platform uses LXCFS or a
VM-based runtime such as Kata Containers). Inside a container, read
`/sys/fs/cgroup/memory.max`, `memory.current` and `memory.stat`. Runtimes that size themselves from total
RAM need to be told the limit or must read the cgroup: JVMs with cgroup v2 support (JDK 15, 11.0.16,
8u372 and later) size the default heap as a percentage of the limit (`-XX:MaxRAMPercentage`, 25% by
default); Go does not read the memory limit at all, so `GOMEMLIMIT` must be set.

On a host, the column to read in `free` is **available**, the kernel's estimate of memory obtainable
without swapping, which includes reclaimable cache. A healthy server often has little "free" memory
and plenty "available".

### Limits, high water marks and pressure

| cgroup v2 file | Meaning |
|---|---|
| `memory.max` | hard limit; reaching it triggers reclaim, then the OOM killer |
| `memory.high` | soft limit; above it the group is throttled and reclaimed hard, never OOM-killed for it |
| `memory.low` / `memory.min` | protection from reclaim caused by pressure elsewhere (best-effort / hard), within what ancestors are protected |
| `memory.peak` | highest usage seen (Linux 5.19+); ideal for sizing limits |
| `memory.current`, `memory.stat` | usage, and its breakdown (`anon`, `file`, `shmem`, `slab`, ...) |
| `memory.events` | how often `low`, `high`, `max`, `oom`, `oom_kill` happened |
| `memory.pressure` | PSI: `some` (at least one task stalled on memory) and `full` (all non-idle tasks stalled) |
| `memory.swap.max` | swap the group may use |

Kubernetes sets `memory.max` from the limit. The MemoryQoS feature (beta and on by default since 1.37)
writes `memory.high` only if `memoryThrottlingFactor` is configured, and with the
`TieredReservation` policy sets `memory.min` for Guaranteed and `memory.low` for Burstable pods.

Two more mechanisms complete the picture. **Dirty pages**: writes land in the page cache first and are
written back later; when too much is dirty (`vm.dirty_ratio`, `vm.dirty_background_ratio`, applied per
cgroup in v2), writers are slowed down until writeback catches up, which looks like random write
latency. **Swappiness**: `vm.swappiness` sets how willing the kernel is to swap anonymous memory rather
than drop cache; cgroup v2 has no per-cgroup swappiness, only `memory.swap.max`. Userspace OOM killers
(systemd-oomd, earlyoom) act on memory pressure before the kernel's OOM killer does.

### What else takes memory

- **Kernel memory** charged to the cgroup: socket buffers, page tables, slab (dentries, inodes), counted
  in `memory.current`.
- **tmpfs and `emptyDir: medium: Memory`**: files in RAM counted as `shmem` against the limit; they do
  not go away when processes exit.
- **Runtime overhead**: a JVM's metaspace, thread stacks, code cache and direct buffers sit outside the
  heap, so a heap of 75% of the limit can still OOM.
- **Huge pages**: 2 MiB pages reduce TLB misses for large heaps; transparent huge pages (THP) do it
  automatically but can cause latency spikes (compaction) and memory bloat. Advice differs by product
  (Redis asks for THP off; recent MongoDB versions recommend it on), so follow the vendor. Explicitly
  reserved huge pages (HugeTLB) are accounted by the `hugetlb` controller, not in `memory.current`;
  Kubernetes exposes them as `hugepages-2Mi` resources.

## Hands-on

```bash
bash labs/01-linux-internals/run-a3.sh      # about 2 minutes; reuses handbook-linux-lab:1
```

Commands to know:

```bash
free -h                                          # host view; read "available"
cat /sys/fs/cgroup/memory.{max,current,events,pressure}; grep -E '^(anon|file|shmem) ' /sys/fs/cgroup/memory.stat
ps -eo pid,vsz,rss,comm --sort=-rss | head      # VSZ and RSS (kB)
grep -E 'Rss|Pss' /proc/<pid>/smaps_rollup      # RSS vs PSS
cat /proc/<pid>/oom_score /proc/<pid>/oom_score_adj
vmstat 1                                         # si/so = swap in/out; free, buff, cache
grep -E 'pgmajfault|pgscan|pgsteal|oom_kill' /proc/vmstat
dmesg | grep -i -A5 'out of memory'              # global and cgroup OOM reports, with the victim
kubectl describe pod <p> | grep -A3 'Last State' # Reason: OOMKilled
```

Break-it exercises (predict first; details on the [lab page](../labs/linux-internals.md)):

1. Write 200 MiB to a tmpfs inside a container limited to 128 MiB. Is the writer OOM-killed?
2. Set `--memory 128m` but allow swap (`--memory-swap 512m`) and repeat section 5. What happens, and how
   fast?
3. Run section 6 with `oom_score_adj` −1000 on the largest process.
4. On a VM (not in a container), set `vm.overcommit_memory=2` and allocate more than `CommitLimit −
   Committed_AS` from `/proc/meminfo`. What fails, and when?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Container `OOMKilled`, node has free memory | The container's own `memory.max` | Exit 137, `OOMKilled: true`; `memory.events` `oom_kill` | Raise the limit, or reduce usage; size runtimes to the limit |
| Random process killed on a host | Global OOM | `dmesg`: "Out of memory: Killed process ..." | Limits on workloads; `oom_score_adj` for critical daemons; more memory |
| "Memory is almost full" alarm on a healthy server | Page cache counted as used | `free` "available" high; `file` large in `memory.stat` | Alert on working set or available memory |
| Pod evicted, not OOM-killed | kubelet eviction on node memory pressure | Pod status `Evicted`, reason memory pressure | Requests that match usage; node allocatable reserves |
| JVM container OOM-killed with heap well below limit | Non-heap memory: metaspace, threads, direct buffers | Native memory tracking; RSS above heap | Heap 60 to 75% of the limit; cap direct memory and thread counts |
| Slow everything, high major faults | Working set larger than memory; thrashing | `pgmajfault` rising; `memory.pressure` high | More memory, smaller working set, faster storage |
| Sum of RSS exceeds RAM | Shared pages counted in each RSS | PSS much lower than RSS | Use PSS (`smem`) for accounting |
| Memory usage grows after file-heavy jobs | Page cache or dirty pages | `file`, `file_dirty`, `file_writeback` in `memory.stat`; `Dirty` in `/proc/meminfo` | Usually nothing; tune dirty ratios for write bursts |

## Trade-offs and alternatives

- **Memory limits equal to requests or higher.** (Guaranteed QoS needs CPU and memory requests equal to
  limits in every container.) Equal values make OOM kills
  predictable and protect the node; higher limits pack more but let pods compete and get evicted under
  pressure. Default for important services: memory limit equal to request, sized from observed peak plus
  margin.
- **Swap or no swap.** Swap turns sudden OOM kills into gradual slowdowns and hides leaks for longer.
  Kubernetes long required swap off; since 1.34 node swap is GA, in `LimitedSwap` mode for Burstable pods
  only.
  Default: off for latency-sensitive services; consider limited swap for batch.
- **`memory.high` before `memory.max`.** Throttling before the hard limit gives time to react but turns
  OOMs into slowness that is harder to notice. Use with pressure alerts.

## Production concerns

- **Alert on working set against the limit** and on `oom_kill` events and restarts with reason
  `OOMKilled`, not on raw usage.
- **Runtime settings from the limit**: JVM `MaxRAMPercentage`, Go `GOMEMLIMIT`, Node.js
  `--max-old-space-size`, database buffer pools.
- **Node reserves** (`system-reserved`, `kube-reserved`, eviction thresholds) so the kubelet evicts before
  the kernel kills system daemons.
- **Memory pressure (PSI)** on nodes and pods as an early signal.

## Common misconceptions

- **"Free memory near zero means trouble."** Page cache fills spare memory on purpose; read "available".
- **"RSS is how much memory a process uses."** It double-counts shared pages and ignores what it could
  reclaim.
- **"malloc fails when memory runs out."** With overcommit, allocation succeeds; the OOM killer acts when
  pages are touched.
- **"A container cannot be OOM-killed while the node has free memory."** Its own limit is what matters.
- **"Few major faults means fast I/O."** Readahead means a cold read can count one major fault and still
  take much longer than a warm one.
- **"The OOM killer kills the newest or the culprit process."** It kills the one with the highest
  badness, mostly the largest, shifted by `oom_score_adj` scaled to the limit.

## Interview section

### Say it out loud (about 60 seconds)

> Processes get virtual memory; physical pages are allocated on first touch, which is a minor fault, so
> reserving a gigabyte cost 9 MB of RSS in a lab until it was written. Memory is anonymous or file-backed;
> file-backed page cache is reclaimable, so a container limited to 128 MB read 512 MB of files with the
> limit reached about 700 times and no OOM. A limit counts both, and when reclaim cannot free enough, the OOM
> killer SIGKILLs the process with the highest badness, mostly the largest, shifted by oom_score_adj
> scaled to the limit: in a lab the largest died, and an adjustment of 1000 made a smaller one the
> victim instead. RSS
> double-counts shared pages, so I use PSS for accounting, and working set rather than usage for alerts.
> Inside containers, free shows the host; I read the cgroup files.

### Fundamental

**Q1. `free` shows almost no free memory on a production server. Is that a problem?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** page cache and the "available" figure.

**Strong answer.** Usually not. Linux uses spare RAM as page cache for file contents, and that cache is
reclaimed as soon as programs need memory. The figure to read is "available", the kernel's estimate of
memory that can be obtained without swapping. I would worry if available is low, if the system is
swapping (`vmstat` `si`/`so`), if major faults are rising, or if memory pressure (PSI) shows stalls. In a
lab, a container read four times its memory limit through the cache without an OOM, because the cache
was reclaimed each of the roughly 700 times it reached the limit.

**Follow-ups.** *Inside a container?* `free` shows the host; read `memory.current` and `memory.stat`.
*What is buff/cache?* Page cache and buffers, mostly reclaimable.

**Weak answer:** "Yes, add memory."

</details>

**Q2. What is the difference between RSS and PSS, and when does it matter?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** accounting for shared memory.

**Strong answer.** RSS counts all pages a process has in memory, including shared ones (libraries,
shared files, copy-on-write pages after fork). PSS divides each shared page by the number of processes
sharing it. It matters whenever you add numbers up: in a lab, two processes reading the same 100 MiB
file each showed about 110 MB RSS but 55 MB PSS, so summing RSS reported twice the memory actually
used. Pre-fork servers (PostgreSQL, gunicorn workers) are the classic case where summed RSS looks
alarming and PSS is reasonable.

**Follow-ups.** *What would killing the process free?* Its USS (private pages). *Where do you read PSS?*
`/proc/<pid>/smaps_rollup`, or `smem`.

**Weak answer:** "PSS is more accurate RSS."

</details>

### Senior

**Q3. A pod is OOMKilled although the node has 20 GB free and the dashboard showed the pod at 60% of
its limit. Explain.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** cgroup OOM versus node memory, and sampling.

**Strong answer.** The kill is decided by the container's own `memory.max`, not by the node, so free node
memory is irrelevant. The dashboard average hides spikes: metrics are scraped every 15 to 60 seconds,
and an allocation burst can go from 60% to the limit and get killed between two samples. Anonymous
memory is what cannot be reclaimed, so a spike in heap, a large request body, an unbounded cache, or
native memory outside a JVM's heap is enough. I would confirm with `OOMKilled` in the pod status and
`oom_kill` in `memory.events` (or the kernel log), check which process was killed, and look at the
application's own memory metrics at higher resolution. Fixes: a limit based on peak plus margin, a
runtime configured from the limit, and bounded buffers. In a lab, allocating past a 128 MiB limit gave
exit 137 and `OOMKilled: true` on a machine with 15 GiB.

**Follow-ups.** *Eviction or OOM kill?* Eviction is the kubelet acting on node pressure and shows as
`Evicted`; OOMKilled is the kernel. *Would swap help?* It delays the kill at the cost of latency.

**Weak answer:** "The node ran out of memory."

</details>

**Q4. How does the OOM killer choose its victim, and how do you influence it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** badness and `oom_score_adj`.

**Strong answer.** Within the cgroup that hit its limit (or the whole system for a global OOM), the
kernel computes a badness for each process from its memory (resident pages, swap and page tables) and
adds `oom_score_adj`, from −1000 to 1000, scaled so that 1000 is worth the whole limit (or all memory, for
a global OOM). It kills the highest. −1000 exempts a process.
In a lab with a 140 MiB and a 100 MiB process, the larger died; with `oom_score_adj` 1000 on the smaller,
the smaller died and the larger survived. Kubernetes sets the adjustment by QoS class (BestEffort 1000,
Guaranteed −997) and, on cgroup v2, uses `memory.oom.group` so a container's processes die together. On hosts,
critical daemons such as sshd get negative adjustments.

**Follow-ups.** *Where is the decision logged?* The kernel log: the OOM report lists candidates and the
victim. *Why kill the whole group?* A container with one process killed is often broken but running.

**Weak answer:** "It kills the process that caused the problem."

</details>

### Staff

**Q5. Design memory sizing for a fleet of JVM services on Kubernetes.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** turning memory mechanics into a policy.

**Strong answer.** Memory request equal to limit for services, so OOM behaviour is predictable and
nodes are not overcommitted on memory, which cannot be throttled like CPU. Limit from measured peak
working set plus margin, revisited with data. JVM configured from the container limit: heap via
`MaxRAMPercentage` at 60 to 75%, with explicit caps on metaspace, direct memory and thread counts, since
non-heap memory is what usually crosses the limit. Alerts on working set against limit, on OOMKilled
restarts and on memory PSI. Nodes with `system-reserved`, `kube-reserved` and eviction thresholds so the
kubelet evicts before the kernel kills system daemons. Load tests that include memory-heavy paths and
long runs to catch leaks, with `memory.peak` to size limits. Swap off for latency-sensitive services.

**Follow-ups.** *Why not limits above requests?* Memory overcommit on nodes means eviction or global OOM
under load. *How do you find leaks?* Working set growth over days, heap dumps, native memory tracking.

**Weak answer:** "Set -Xmx to the limit."

</details>

More entries: [interview bank, Linux](../interview-bank/linux.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Overcommit (measured) | 1 GiB reserved: RSS 9 MB; touched: RSS 1 GiB, one minor fault per 4 KiB page |
| Minor vs major fault | minor: no I/O; major: started I/O. First disk read: 1 major, 15 ms; second 1 ms |
| RSS vs PSS (measured) | 100 MiB shared file: RSS about 110 MB each, PSS about 55 MB |
| Page cache under a limit | 512 MiB read under 128 MiB: `max` event 702 times, `oom_kill` 0 |
| OOM | anonymous memory over `memory.max` → SIGKILL, exit 137, `OOMKilled` |
| Victim | highest badness: memory + `oom_score_adj` × limit / 1000 (−1000 exempts) |
| Containers | `free`/`/proc/meminfo` show the host; read `memory.max`, `memory.current`, `memory.stat` |
| Working set | usage − inactive file cache (kubelet, `kubectl top`) |
| cgroup knobs | `memory.max` (OOM), `memory.high` (throttle), `memory.low`/`min` (protect), `memory.events` |
| overcommit_memory | 0 heuristic (default), 1 always, 2 strict |

```text
cat /sys/fs/cgroup/memory.{max,current,events}    grep -E 'Rss|Pss' /proc/PID/smaps_rollup    dmesg | grep -i 'out of memory'
```

## Self-check

<details markdown="1"><summary>1. Why did reserving 1 GiB not raise RSS?</summary>

Physical pages are allocated on first touch (a minor fault per page); a reservation is only address
space.

</details>

<details markdown="1"><summary>2. Why did the first disk read show only one major fault but take 15 times longer?</summary>

Most likely the first fault started readahead, which brought in the following pages; later faults found
them present or in flight and were counted as minor.

</details>

<details markdown="1"><summary>3. Why did reading 512 MiB under a 128 MiB limit not cause an OOM kill?</summary>

Page cache is reclaimable: the kernel reclaimed cached pages each time the limit was about to be
exceeded (about 700 times).

</details>

<details markdown="1"><summary>4. Why can a container be OOM-killed on a node with plenty of free memory?</summary>

The kill is triggered by the container's own `memory.max` when its anonymous memory cannot be
reclaimed.

</details>

<details markdown="1"><summary>5. Why did the smaller process die once its oom_score_adj was 1000?</summary>

The adjustment, scaled to the 300 MiB limit, raised its badness above the larger process's.

</details>

<details markdown="1"><summary>6. Two pre-forked workers each show 500 MB RSS. Are they using 1 GB?</summary>

Not necessarily: shared pages count in each RSS; PSS gives the fair split.

</details>

## Sources

- Linux kernel documentation: cgroup v2 memory controller; overcommit accounting; PSI. <https://docs.kernel.org/admin-guide/cgroup-v2.html#memory>
- `proc(5)`: `/proc/<pid>/status`, `smaps_rollup`, `oom_score`, `oom_score_adj`, `/proc/meminfo`. <https://man7.org/linux/man-pages/man5/proc.5.html>
- Kernel documentation: overcommit accounting (`vm.overcommit_memory`). <https://docs.kernel.org/mm/overcommit-accounting.html>
- `posix_fadvise(2)`, `mmap(2)`, `getrusage(2)` (major and minor faults). <https://man7.org/linux/man-pages/man2/getrusage.2.html>
- Kubernetes documentation: node-pressure eviction; resource management; Pod QoS classes. <https://kubernetes.io/docs/concepts/scheduling-eviction/node-pressure-eviction/>
- cAdvisor metrics (`container_memory_working_set_bytes`). <https://github.com/google/cadvisor/blob/master/docs/storage/prometheus.md>
