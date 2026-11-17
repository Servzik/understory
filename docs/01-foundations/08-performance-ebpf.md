# A8 Performance tooling and eBPF basics

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-18
**Prerequisites:** [A1](01-processes-signals.md) to [A7](07-filesystems-io.md); [A18](18-numbers.md) for
latency distributions.

**Progress**

- [ ] I can run a structured first pass on a slow machine and say what each command tells me
- [ ] I can choose between strace, perf and eBPF tools, and say what each costs
- [ ] I can explain how an eBPF program is verified and attached
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

"The box is slow" is the most common and least specific report an SRE gets. Without a method, people
guess, restart things, or reach for the tool they know, which may slow the system down further. With
one, a few minutes of reading standard counters say which resource is in trouble, and a targeted tool
says why. Interviews test the method, the costs of the tools (strace on a production database is a
classic outage cause) and eBPF, which underpins much of today's observability and networking.

## Mental model

Two checklists organise the first pass:

- **USE** (Brendan Gregg), for every resource (CPU, memory, disks, network, and software resources such
  as locks and pools): **U**tilisation (how busy), **S**aturation (how much work waits), **E**rrors.
- **RED** (Tom Wilkie), for every service: **R**ate (requests per second), **E**rrors, **D**uration (the
  latency distribution).

Then tools at three levels of detail and cost: **counters** (`vmstat`, `iostat`, `/proc`, PSI) are nearly
free and always on; **tracers** record individual events (`strace`, `perf trace`, eBPF tools); **profilers**
sample where time goes (`perf record`, continuous profilers). eBPF lets you run small, verified programs
inside the kernel at almost any event, which makes tracing cheap enough for production.

The lab runs in a privileged container on Docker Desktop's Linux 6.18 kernel with bpftrace 0.23.2,
perf 6.12 and strace 6.13; every output below is from the tested run.

## How it actually works

### The first 60 seconds

```text
  procs -----------memory---------- ---swap-- -----io---- -system-- -------cpu-------
   r  b   swpd   free   buff  cache   si   so    bi    bo   in   cs us sy id wa st gu
   0  0      0 14800728  39572 601256    0    0  4918   710 1798    0  0  0 100  0  0  0
```

A sequence worth knowing by heart, from Brendan Gregg's Netflix article on the first 60 seconds of an
investigation, plus pressure stall information (Linux 4.20, newer than the article). Each command answers
one question:

| Command | Question |
|---|---|
| `uptime` | load trend: rising or falling ([A2](02-cpu-scheduling.md)) |
| `dmesg -T \| tail` | OOM kills, disk or network errors, hung tasks |
| `vmstat 1` | run queue (`r`), blocked tasks (`b`), swapping (`si`/`so`), CPU split including `wa` and `st` |
| `mpstat -P ALL 1` | one CPU saturated while others idle (a single-threaded bottleneck) |
| `pidstat 1` | which processes use CPU; `pidstat -w` for context switches |
| `iostat -xz 1` | disk latency and queue ([A7](07-filesystems-io.md)) |
| `free -m` | available memory, page cache ([A3](03-memory.md)) |
| `sar -n DEV 1`, `sar -n TCP,ETCP 1` | network throughput, connection rates, retransmits |
| `top` | an overview to check the others against |
| `cat /proc/pressure/*` (addition) | CPU, memory and I/O pressure as time lost |

The first pass decides which resource to look at; the deep tools come after.

### strace, and why it is dangerous in production

```text
  plain (median of 5): 0.035 s   strace (1 run): 20.686 s   bpftrace counting every dd syscall (median of 5): 0.043 s
  bpftrace counted, over 5 runs: @calls: 2000240
```

The workload, 200,000 one-byte reads and as many writes (about 400,000 system calls), took 0.035 s
normally and 20.7 s under `strace`: 591 times slower. `strace` uses `ptrace`: the kernel stops the traced
process at every system call entry and exit (two stops, about four context switches, per call) and
switches to the `strace` process, which reads the arguments and lets it continue. The slowdown scales with
the system-call rate, so this `dd`, which does nothing else, is close to the worst case; a busy database
or proxy can still slow down by one or two orders of magnitude, enough to trigger timeouts and failovers.
The same count done with eBPF inside the kernel took 0.043 s, within noise of the plain run (400,048
calls per run: a read and a write per byte, plus about 48 after `dd` started).

`strace` is still the fastest way to answer "what is this process trying to do", on a test machine or a
process that is already broken:

```text
  program says: no configuration found
  openat(AT_FDCWD, "/etc/myapp/config.yaml", O_RDONLY|O_CLOEXEC) = -1 ENOENT (No such file or directory)
  openat(AT_FDCWD, "/root/.myapp.yaml", O_RDONLY|O_CLOEXEC) = -1 ENOENT (No such file or directory)
```

The program only said "no configuration found"; the trace showed the two paths it tried. `strace -c`
summarises instead of printing every call:

```text
  % time     seconds  usecs/call     calls    errors syscall
  ------ ----------- ----------- --------- --------- ----------------
   99.06    0.173511           8     20062        19 newfstatat
    0.31    0.000549           8        66           rt_sigaction
```

Useful options: `-f` (follow children and threads), `-p <pid>` (attach), `-e trace=openat,connect`
(filter), `-T` (time in each call), `-tt` (timestamps), `-k` (stack per call). A filter alone only shrinks the
output: the process still stops at every call. `--seccomp-bpf` (strace 5.3 and later) installs the filter in
the kernel so only matching calls stop the process. `ltrace` does the same for library calls, with similar
or higher overhead. For production, prefer `perf trace` or eBPF tools such as
`opensnoop` and `execsnoop`.

### perf: sampling where CPU time goes

```text
      99.84%  [.] hot_hash    -      -
       0.16%  [k] __schedule  -      -
```

`perf record -F 999 -g ./hot` sampled the program's stack 999 times a second; `perf report` attributed
99.8% of samples to `hot_hash` (the cheap `cold_sum` was too small to show). Sampling costs little and shows where time goes without changing the
program. Stack traces need frame pointers or debug information: the lab compiled with
`-fno-omit-frame-pointer`, and several distributions now build their packages with frame pointers for
this reason. Flame graphs (`perf script` into Brendan Gregg's FlameGraph scripts, or `perf report --stdio`
for text; `perf report -g caller` shows call chains) turn thousands of stacks into one picture. `perf top` is the live version.

`perf stat` counts events:

```text
  628.56 msec task-clock                       #    1.000 CPUs utilized
  1      context-switches                 #    1.591 /sec
  59      page-faults                      #   93.866 /sec
  <not supported>      cycles
  <not supported>      instructions
```

Software counters worked; hardware counters (cycles, instructions, cache misses) were "not supported"
because this VM's hypervisor does not expose the CPU's performance monitoring unit. Many cloud instance
types do expose it; check before planning to measure instructions per cycle.

### eBPF: small programs inside the kernel

An eBPF program is bytecode that a tool (bpftrace, bcc, a Go or Rust program using libbpf) loads with the
`bpf()` system call and attaches to an event: a kernel function (**kprobe**, **kretprobe**, or the cheaper
**fentry/fexit**), a stable **tracepoint**, a user-space function (**uprobe**) or static marker (**USDT**),
a perf event (sampling), or a networking hook (**XDP**, **tc**, cgroup socket hooks). The program runs each
time the event fires, in the kernel, and stores results in **maps** (hash tables and arrays, with per-CPU and
LRU variants, ring buffers, stack-trace maps) that user space reads; tools build histograms on top of hash
and array maps. Aggregating in the kernel is what makes it cheap: the lab's counter added a counter
increment per system call instead of two ptrace stops.

A latency histogram measured entirely in the kernel, of a program sleeping alternately 3 and 10 ms:

```text
  @usecs:
  [2K, 4K)              27 |@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@|
  [4K, 8K)               0 |                                                    |
  [8K, 16K)             27 |@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@|
```

```bash
bpftrace -e 'tracepoint:syscalls:sys_enter_clock_nanosleep /pid == 1234/ { @s[tid] = nsecs; }
             tracepoint:syscalls:sys_exit_clock_nanosleep /@s[tid]/ { @usecs = hist((nsecs - @s[tid]) / 1000); delete(@s[tid]); }'
```

The same pattern gives disk I/O latency (`biolatency`), scheduler run-queue latency (`runqlat`), TCP
retransmits with addresses (`tcpretrans`), new processes (`execsnoop`) and file opens (`opensnoop`) for
the whole machine at once, which no per-process tracer can do. **BTF** (type information for the running
kernel, in `/sys/kernel/btf/vmlinux`, present here) lets one compiled program run across kernel versions
("compile once, run everywhere", CO-RE).

### The verifier: why an eBPF program cannot crash the kernel

```text
  an infinite loop:
    ERROR: Error loading BPF program for BEGIN_1. Use -v for full kernel error log.
    ERROR: Loading BPF object(s) failed.
  reading through a NULL pointer inside a kprobe:
    @x: 0
```

Before a program runs, the kernel's **verifier** simulates every path through it and rejects anything it
cannot prove safe: loops it cannot prove terminate (bounded loops are allowed since Linux 5.3; the lab's
`while (1)` was refused), out-of-bounds access to maps or the stack, use of uninitialised values, calls to
helpers the program type may not use, and programs too large or too complex to check. Untyped pointers
(kprobe arguments, casts like the lab's) cannot be dereferenced directly; reads go through helpers
(`bpf_probe_read_kernel`) that fail safely. In the lab the helper failed on the NULL pointer and left its
destination zeroed, so `@x` was 0 and nothing crashed (bpftrace reports such failures only with `-k`).
BTF-typed pointers in fentry and similar programs can be read directly; the JIT makes those loads fault-safe. Verified programs are then compiled to native code (JIT). Loading programs needs
privileges (`CAP_BPF`, with `CAP_PERFMON` for tracing or `CAP_NET_ADMIN` for networking, since Linux 5.8;
`CAP_SYS_ADMIN` before that and still accepted). Unprivileged eBPF is off by default
(`kernel.unprivileged_bpf_disabled=2`, the kernel default since 5.16) because verifier bugs have been
exploited and programs can be used for Spectre-style leaks.

The verifier makes programs safe for the kernel, not free: a probe on a function called millions of times
a second still costs CPU, and tracing everything with user-space output (`printf` per event) brings back
the overhead eBPF avoids.

### What eBPF is used for beyond tracing

Cilium (Kubernetes networking and network policy, able to replace kube-proxy and its iptables rules), Katran and other XDP load balancers,
Falco and Tetragon (runtime security), Pixie and Parca (observability, continuous profiling), and
systemd's own per-unit network filtering. In interviews it is enough to know the hooks, the maps, the
verifier and the privilege model.

## Hands-on

```bash
bash labs/01-linux-internals/run-a8.sh      # about 1.5 minutes; builds handbook-perf-lab:1 once
```

Commands to know:

```bash
uptime; dmesg -T | tail; vmstat 1; mpstat -P ALL 1; pidstat 1; iostat -xz 1; free -m; sar -n DEV,TCP,ETCP 1
strace -f -tt -T -e trace=openat,connect -p <pid> -o /tmp/trace.txt     # test machines, or broken processes
strace -c -f -p <pid>                                                    # summary
perf top; perf record -F 99 -g -p <pid> -- sleep 30; perf report --stdio
perf stat -e task-clock,context-switches,cycles,instructions -p <pid> -- sleep 10
bpftrace -e 'tracepoint:raw_syscalls:sys_enter { @[comm] = count(); }'  # system calls by process
bpftrace -l 'tracepoint:block:*'                                         # what can be traced
execsnoop-bpfcc; opensnoop-bpfcc; biolatency-bpfcc; runqlat-bpfcc; tcpretrans-bpfcc   # bcc tools (names vary by distribution)
```

Break-it exercises (predict first; details on the [lab page](../labs/linux-internals.md)):

1. Run the overhead test with `strace -c` instead of `strace -o /dev/null`. Is it faster?
2. Rebuild `hot.c` without `-fno-omit-frame-pointer`, record again with `perf record -g`, and compare
   `perf report -g caller` output. What happens to the call chains?
3. Change the histogram to `tracepoint:syscalls:sys_exit_read` and plot `args.ret` (bytes read).
4. Write a bounded loop (`unroll(10)` or `while ($i < 10)`) in bpftrace. Does the verifier accept it?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Production service times out while being debugged | strace's ptrace stops (591× in the lab's worst case) | Latency jumps when strace attaches | Use perf trace or eBPF; strace only on copies or broken processes |
| perf shows hex addresses, no function names | Missing symbols | `[unknown]` frames | Install debug symbols; keep symbols for deployed builds |
| perf stacks stop after one frame | No frame pointers | Shallow call graphs | Build with frame pointers, or `--call-graph dwarf` |
| `<not supported>` for cycles | Hypervisor hides the PMU | `perf stat` output | Use an instance type with PMU access, or software counters |
| bpftrace "Error loading BPF program" | Verifier rejected it | `-v` shows the verifier log | Bound loops, check map lookups, simplify |
| bpftrace cannot attach to a function | Function inlined, renamed, or not traceable | `bpftrace -l` does not list it | Use a tracepoint or a neighbouring function |
| eBPF tools missing in containers | No privileges or no BTF | Permission errors; no `/sys/kernel/btf/vmlinux` | Run privileged on the node, or a daemonset with the right capabilities |
| Tracing adds noticeable CPU | Probe on a very hot function, per-event output | CPU rises with tracing | Aggregate in maps, sample, probe less frequent events |

## Trade-offs and alternatives

- **strace or eBPF.** strace needs nothing installed, works everywhere and shows full arguments; it costs
  orders of magnitude in performance. eBPF tools need a recent kernel, privileges and tooling; they cost
  little. Default: strace on test systems and broken processes, eBPF in production.
- **Sampling or tracing.** Sampling (perf, continuous profilers) is cheap and statistical: good for "where
  does CPU go". Tracing records every event: needed for "why did this one request wait", at higher cost.
  Default: continuous sampling always on, tracing on demand.
- **Ad-hoc tools or platform observability.** One-off bpftrace scripts are flexible and leave nothing
  behind; agents (Parca, Pixie, Tetragon) give history and fleet-wide views at a constant cost. Default:
  both: agents for the baseline, ad-hoc tools for investigations.

## Production concerns

- **A written first-response checklist** (USE for hosts, RED for services) so on-call engineers start the
  same way.
- **Debug symbols and frame pointers** kept for production builds, so profiles are readable.
- **Privilege boundaries**: who may run eBPF and perf on production nodes (it can read kernel memory and
  other processes' data).
- **Continuous profiling** for CPU-heavy services, so the "before" profile exists when a regression appears.

## Common misconceptions

- **"strace is harmless."** It stopped the process at every system call: 591 times slower in the lab.
- **"eBPF programs run with no checks."** The verifier proves them safe before loading.
- **"eBPF is free."** It is cheap per event; hot probes and per-event output still cost.
- **"High CPU means the application is busy."** It can be the kernel (system time), steal time, or
  spinning; split it with `mpstat` and `perf`.
- **"perf shows everything."** Without symbols and frame pointers its stacks are useless, and in many VMs
  hardware counters are unavailable.

## Interview section

### Say it out loud (about 60 seconds)

> I start with a method: USE for each resource, utilisation, saturation and errors, and RED for each
> service. The first minute is uptime, dmesg, vmstat, mpstat, pidstat, iostat, free, sar for the network,
> top, and pressure stall information; that tells me which resource to dig into. Then the right tool. strace
> shows exactly which system calls fail, but it stops the process at every call: in a lab it made a
> syscall-heavy workload 591 times slower, so not on a busy production process. perf samples where CPU
> goes, 99.8% in one function in the lab, if symbols and frame pointers exist. eBPF runs small programs in
> the kernel at tracepoints, kprobes and uprobes, aggregates in maps, and counted the same calls within
> noise of the plain run; the verifier rejected an infinite loop, and unsafe reads go through helpers.

### Fundamental

**Q1. "The box is slow." What do you do in the first minute?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** a structured method rather than guessing.

**Strong answer.** I work through cheap counters before any tracer: `uptime` for the load trend,
`dmesg -T | tail` for OOM kills or hardware and disk errors, `vmstat 1` for run queue, blocked tasks,
swapping and the CPU split including iowait and steal, `mpstat -P ALL 1` for a single hot CPU,
`pidstat 1` for which processes, `iostat -xz 1` for disk latency and queues, `free -m` for available
memory, `sar -n DEV,TCP,ETCP 1` for network throughput and retransmits, and `/proc/pressure/*`. That is
the USE method per resource. Then I pick a deep tool for the resource that looks wrong: perf for CPU,
eBPF tools like `biolatency` or `runqlat` for latency, and so on.

**Follow-ups.** *What would make you look at the network first?* Retransmits or errors in `sar -n ETCP`,
or a service-level RED signal pointing at a dependency. *What is steal?* Time the hypervisor gave to
someone else.

**Weak answer:** "Restart the service and see if it helps."

</details>

**Q2. Why is strace dangerous in production?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** understanding the mechanism and cost.

**Strong answer.** It is built on `ptrace`: the kernel stops the traced process at every system call entry
and exit and wakes the tracer, which reads registers and memory and resumes it. That is two stops,
about four context switches, per system call. In a lab, `dd` with one-byte blocks, about 400,000 tiny
system calls, went from 0.035 s to 20.7 s under strace, 591 times slower. That is close to the worst case,
since the cost scales with the system-call rate, but a busy database or proxy can still slow enough to
time out clients and fail over. I use it on test machines, on processes that are already broken, or briefly
with `--seccomp-bpf` and a narrow filter so only matching calls stop the process, and otherwise eBPF-based
tools: counting the same calls with bpftrace was within noise of the plain run.

**Follow-ups.** *Does `-c` avoid the cost?* No, it still stops at each call. *What about `perf trace`?* Lower
overhead, built on the kernel's tracing infrastructure.

**Weak answer:** "It produces too much output."

</details>

### Senior

**Q3. What can eBPF see that strace cannot, and what stops an eBPF program from crashing the kernel?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** eBPF's model and its safety guarantees.

**Strong answer.** strace sees one process's system calls. eBPF programs attach to almost any kernel
event (tracepoints, kprobes and fentry on kernel functions, uprobes in user programs, perf events,
networking hooks), for every process at once, and aggregate in kernel maps, so you can get a histogram of
disk I/O latency, run-queue latency or TCP retransmits for the whole machine at little cost. Safety comes
from the verifier: before loading, it checks every path and rejects programs that could loop forever,
access memory out of bounds or use uninitialised data; arbitrary memory is read through helpers that fail
safely. In a lab the verifier refused an infinite loop, and a read through a NULL pointer failed safely and
yielded 0.
Programs are then JIT-compiled. Loading needs `CAP_BPF` plus `CAP_PERFMON` or `CAP_NET_ADMIN`, or `CAP_SYS_ADMIN`.

**Follow-ups.** *What is BTF for?* Type information so one compiled program works across kernel versions.
*Are bounded loops allowed?* Yes, since Linux 5.3.

**Weak answer:** "eBPF is a faster strace."

</details>

**Q4. A service uses 100% of one CPU and latency is high. How do you find out why?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** CPU profiling in practice.

**Strong answer.** `mpstat -P ALL` confirms one saturated CPU, which suggests a single thread; `top -H`
or `pidstat -t` finds which thread. Then `perf record -F 99 -g -p <pid> -- sleep 30` and `perf report`, or
a flame graph, shows which functions the samples land in. In a lab, perf attributed 99.8% of samples to a
single hot function. I need symbols and frame pointers, or the stacks are useless. If the time is system
time, the stack shows which kernel path (locks, page faults, network); if it is user time in a runtime
like the JVM or Python, the runtime's own profiler or perf maps resolve the frames. The fix is either the
code (algorithm, lock) or parallelism.

**Follow-ups.** *How much does perf sampling cost?* At 99 Hz, very little. *Why might perf show nothing
useful in a container?* Missing symbols in the image, or no permission to read the PMU.

**Weak answer:** "Add more CPUs."

</details>

### Staff

**Q5. Design observability for performance across a large fleet.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** turning tools into an always-on capability.

**Strong answer.** Three layers. Always-on, cheap: USE metrics per node and RED metrics per service,
including pressure stall information, run-queue latency and disk latency histograms collected by an
eBPF-based agent, and request latency distributions from the services. Always-on, sampled: continuous
profiling (perf-based or eBPF-based, such as Parca) for CPU-heavy services, keeping a history so
regressions are visible by comparing before and after. On demand: a safe, audited way to run bpftrace and
perf on a node or pod during incidents, with pre-written scripts. Supporting work: frame pointers and
symbols in production builds, kernel versions with BTF, and a policy on who may run tracing, since it can
read sensitive data. And a runbook: the first-60-seconds checklist, then which tool for which signal.

**Follow-ups.** *Cost of continuous profiling?* Typically under 1% of CPU at the usual 19 to 100 Hz; measure
it. *Why not strace in the runbook?* Its overhead.

**Weak answer:** "Install an APM agent."

</details>

More entries: [interview bank, Linux](../interview-bank/linux.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Methods | USE per resource (utilisation, saturation, errors); RED per service (rate, errors, duration) |
| First 60 s | `uptime`, `dmesg -T`, `vmstat 1`, `mpstat -P ALL 1`, `pidstat 1`, `iostat -xz 1`, `free -m`, `sar -n DEV,TCP,ETCP 1`, `top`; plus PSI |
| strace overhead (measured) | 0.035 s → 20.7 s (591×, ~400,000 syscalls); bpftrace count 0.043 s (within noise) |
| strace uses | which call fails (`ENOENT` on config paths); `-c` summary; `-f -T -tt -e trace=` |
| perf (measured) | `record -F 999 -g`: 99.8% in `hot_hash`; needs symbols and frame pointers |
| perf stat here | software counters yes; cycles/instructions `<not supported>` (VM) |
| eBPF hooks | kprobe/fentry, tracepoint, uprobe/USDT, perf event, XDP, tc, cgroup |
| eBPF data | maps (hash, array, per-CPU and LRU variants, ring buffer, stack trace); histograms built on top |
| Verifier (measured) | infinite loop rejected; NULL read via helper failed safely, `@x` 0; bounded loops since 5.3 |
| Privileges | `CAP_BPF` + `CAP_PERFMON`/`CAP_NET_ADMIN` (5.8+) or root; BTF in `/sys/kernel/btf/vmlinux` |

## Self-check

<details markdown="1"><summary>1. Why was the workload 591 times slower under strace?</summary>

ptrace stops the process at every system call entry and exit and switches to the tracer, and `dd` with
one-byte blocks does almost nothing but system calls.

</details>

<details markdown="1"><summary>2. Why was the bpftrace count almost free?</summary>

The program ran in the kernel at each event and only incremented a map counter; no process stop or
context switch.

</details>

<details markdown="1"><summary>3. What did perf need to show function names and stacks?</summary>

Symbols and frame pointers (the lab compiled with `-g -fno-omit-frame-pointer`).

</details>

<details markdown="1"><summary>4. Why were cycles and instructions not supported?</summary>

The VM's hypervisor does not expose the CPU's performance monitoring unit.

</details>

<details markdown="1"><summary>5. Why did the verifier reject `while (1)`?</summary>

It cannot prove the loop terminates; programs must provably finish.

</details>

<details markdown="1"><summary>6. Why did reading a NULL pointer in a kprobe not crash anything?</summary>

The read went through a probe-read helper, which failed (`-EFAULT`) and zero-filled the destination.

</details>

## Sources

- Brendan Gregg, The USE Method. <https://www.brendangregg.com/usemethod.html>
- Brendan Gregg and the Netflix performance team, Linux Performance Analysis in 60,000 Milliseconds (Netflix TechBlog, 2015). <https://netflixtechblog.com/linux-performance-analysis-in-60-000-milliseconds-accc10403c55>
- strace `--seccomp-bpf`: strace 5.3 release notes and `strace(1)`. <https://strace.io/>
- Tom Wilkie, The RED Method. <https://grafana.com/blog/2018/08/02/the-red-method-how-to-instrument-your-services/>
- `strace(1)`, `ptrace(2)`, `perf-record(1)`, `perf-stat(1)`. <https://man7.org/linux/man-pages/man1/strace.1.html>
- bpftrace reference guide. <https://github.com/bpftrace/bpftrace/blob/master/man/adoc/bpftrace.adoc>
- Linux kernel documentation: BPF, the verifier, BTF. <https://docs.kernel.org/bpf/verifier.html>
- ebpf.io, What is eBPF. <https://ebpf.io/what-is-ebpf/>
- Brendan Gregg, FlameGraph. <https://github.com/brendangregg/FlameGraph>
