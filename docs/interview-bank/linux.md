# Linux

Questions on Linux internals as they show up in operations: processes and signals, scheduling, memory,
cgroups and namespaces, filesystems, performance tools and kernel tuning. Each entry has a spoken
answer, a follow-up chain and the weak answer to avoid. Entries are added with each chapter.

---

### LIN-01 Why does a container need an init process?

`Platform, SRE · fundamental · processes, containers`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** PID 1's two jobs: signals and reaping.

**Strong spoken answer.** PID 1 in a PID namespace has two special properties. The kernel discards
signals sent to it that it has no handler for, so without a handler it ignores SIGTERM; and it adopts every orphan
in the namespace, so it must call `wait()` for them or they become zombies forever. Most applications
were not written to be PID 1. I measured both: `sleep` as PID 1 ignored `docker stop` for the full
10-second timeout and died of SIGKILL, and a Python program as PID 1 accumulated 20 zombies from 20
short shell commands. With `--init` (tini as PID 1) the same containers stopped in half a second and had
no zombies. So I use tini or `--init` whenever the container runs scripts or forks helpers, and the
exec form of `CMD` in every image.

**Follow-up chain.**

1. *What if the application handles SIGTERM itself?* Then signals are fine, but it must still reap
   orphans if it spawns processes.
2. *Kubernetes alternative?* `shareProcessNamespace: true` makes the pause container PID 1, which reaps.

**Weak answer and red flags.** "To start several services in one container."

**Chapter:** [A1](../01-foundations/01-processes-signals.md#pid-1-and-docker-stop).

</details>

---

### LIN-02 What happens between SIGTERM and SIGKILL when a pod is deleted?

`Platform, SRE · senior · processes, Kubernetes`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The shutdown sequence and its timing.

**Strong spoken answer.** The pod is marked terminating and removed from Service endpoints, while the
kubelet runs any `preStop` hook and then sends SIGTERM to PID 1 of each container. The grace period,
`terminationGracePeriodSeconds`, 30 s by default, counts from the start and includes the `preStop` time.
If the containers are still running when it ends, they get SIGKILL and exit with 137. In that window
the application should fail readiness, finish in-flight requests and exit. Two things commonly go
wrong: the signal never reaches the application (a shell that stays PID 1 because it cannot exec the
command, a script without `exec`, PID 1 without a handler, or SIGTERM inherited as ignored), so every pod takes the full grace period and dies with 137; or the application
exits at once while endpoints are still being updated, so requests fail.

**Follow-up chain.**

1. *Why a `preStop` sleep?* Endpoint removal propagates asynchronously; the sleep covers it.
2. *How do you tell a slow shutdown from an OOM kill?* Both are 137; `OOMKilled` appears in the
   container status only for the latter.

**Weak answer and red flags.** "Kubernetes kills the pod."

**Chapter:** [A1](../01-foundations/01-processes-signals.md#pid-1-and-docker-stop).

</details>

---

### LIN-03 Why can a zombie process not be killed?

`SRE · fundamental · processes`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Process lifecycle precision.

**Strong spoken answer.** Because it is already dead. A zombie has exited and released its memory; what
remains is a process-table entry with its PID and exit status, kept so the parent can read them with
`wait()`. Signals have nothing to act on: in a lab, `kill -9` on a zombie changed nothing, and only the
parent's `waitpid()` removed it, returning exit status 7. To clear zombies you fix or restart the parent;
if the parent dies, the zombies are adopted by PID 1 and reaped there, provided PID 1 reaps.

**Follow-up chain.**

1. *Are zombies harmful?* Individually no; in large numbers they exhaust PIDs.
2. *What is an orphan?* A live process whose parent died; it is re-parented to PID 1 or a subreaper.

**Weak answer and red flags.** "Use kill -9."

**Chapter:** [A1](../01-foundations/01-processes-signals.md#zombies-dead-but-not-yet-collected).

</details>

---

### LIN-04 What is the difference between a thread and a process in the Linux kernel?

`SRE, Platform · senior · processes`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Knowing that both are tasks created by `clone()`.

**Strong spoken answer.** The kernel schedules tasks. A process and a thread are both created with
`clone()`; the flags decide what is shared. A thread shares the address space (`CLONE_VM`), open files,
filesystem information and signal handlers, and joins the creator's thread group (`CLONE_THREAD`), so
all its tasks report the same TGID, which tools show as the PID. `fork()` shares none of that and gets
its own copy-on-write memory. In a lab, a Python program with four threads had five tasks in
`/proc/<pid>/task`, all with one TGID, and `strace` showed the thread's `clone()` with `CLONE_VM` and
`CLONE_THREAD` and the fork's without. Practical consequences: threads count against PID limits, a
signal to a process goes to one thread that does not block it, and `top -H` or `ps -L` show threads.

**Follow-up chain.**

1. *Why does a crash in one thread kill the process?* Fatal signals terminate the whole thread group.
2. *Why do some runtimes prefer processes?* Isolation, and runtimes with a global interpreter lock.

**Weak answer and red flags.** "Threads are smaller processes."

**Chapter:** [A1](../01-foundations/01-processes-signals.md#threads-are-tasks-in-a-thread-group).

</details>

---

### LIN-05 Why is load average not the same as CPU usage?

`SRE · fundamental · CPU`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Knowing exactly what load average counts.

**Strong spoken answer.** Load average is the exponentially damped average, over 1, 5 and 15 minutes,
of the number of tasks that are runnable (running or waiting for a CPU) or in uninterruptible sleep.
CPU usage is the share of time the CPUs were busy. They diverge in three ways: tasks stuck in `D` state on
slow storage or NFS raise load while the CPUs idle; a machine at 100% CPU can have a load of 1 or 100,
depending on how many tasks wait; and load moves slowly, since eight busy processes for 30 seconds raised
the 1-minute figure by only about 2 in a lab. In containers it is also misleading because `/proc/loadavg`
is host-wide: two containers read identical values. For saturation I look at the run queue, PSI and,
in containers, throttling.

**Follow-up chain.**

1. *How do you tell CPU load from I/O load?* `vmstat`: `r` runnable versus `b` blocked; `D` tasks in `ps`.
2. *What should you compare load to?* The number of CPUs.

**Weak answer and red flags.** "Load is the percentage of CPU used."

**Chapter:** [A2](../01-foundations/02-cpu-scheduling.md#load-average-what-it-counts-and-where).

</details>

---

### LIN-06 What is CPU throttling in containers, and how do you detect it?

`Platform, SRE · senior · CPU, cgroups, Kubernetes`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The CFS bandwidth mechanism behind CPU limits.

**Strong spoken answer.** A CPU limit sets `cpu.max`: a quota of CPU time per period, by default 100 ms.
All threads of the container share it across all CPUs. When they use it up, the whole container is
paused until the next period, even if the node is idle. A service with many threads can burn a one-CPU
quota in 25 ms of wall time and then stall for 75 ms. In a lab, a 5 ms task in a container with three
other busy processes and a one-CPU limit took 50 to 62 ms and the container was throttled in all 59
periods, while its average use stayed at the limit. To detect it: `nr_throttled` and `throttled_usec` in
the cgroup's `cpu.stat` (cAdvisor exports them), and `cpu.pressure`. Fixes: raise or remove the limit,
size the runtime's threads to the limit, or give the pod exclusive CPUs.

**Follow-up chain.**

1. *Why does average CPU look fine?* Throttling happens inside 100 ms windows.
2. *Does Go handle this?* Programs built with Go 1.25 or later set `GOMAXPROCS` from the cgroup limit.

**Weak answer and red flags.** "Throttling only happens when the node runs out of CPU."

**Chapter:** [A2](../01-foundations/02-cpu-scheduling.md#quotas-cpumax-and-throttling).

</details>

---

### LIN-07 How do nice, cgroup cpu.weight and cpu.max interact?

`SRE, Platform · senior · CPU`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Separating proportional sharing from hard caps.

**Strong spoken answer.** `nice` and `cpu.weight` are weights: they only matter when CPUs are contended,
and then CPU time is split in proportion. `nice` works between tasks (nice 0 has weight 1024, nice 10 has
110: in a lab they split one CPU 90% to 10%); `cpu.weight` works between cgroups (Docker's
`--cpu-shares` 1024 and 512 became weights 100 and 59 with a recent runc and split a CPU 1.68 to 1), and nice values then
divide a group's share among its own tasks. `cpu.max` is a hard cap per period that applies even when
the machine is idle. Kubernetes maps requests to weights and limits to `cpu.max`.

**Follow-up chain.**

1. *Does nice help an idle machine?* No; a task alone on a CPU gets all of it.
2. *What does `SCHED_IDLE` do?* Gives a task the lowest weight, below nice 19, so it gets very little CPU
   under contention (not strictly none). The cgroup equivalent is `cpu.idle`.

**Weak answer and red flags.** "Nice sets a percentage of CPU."

**Chapter:** [A2](../01-foundations/02-cpu-scheduling.md#the-scheduler-and-weights).

</details>

---

### LIN-08 Why does a container get OOM-killed while the node has free memory?

`Platform, SRE · fundamental · memory, cgroups`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** cgroup limits versus machine memory.

**Strong spoken answer.** The OOM decision is made per cgroup. When a container's memory reaches its
`memory.max`, the kernel first reclaims what it can, mostly page cache; if the rest is anonymous memory
that cannot be reclaimed (and there is no swap), the OOM killer kills a process in that cgroup. The
node's free memory does not matter. In a lab, a container limited to 128 MiB allocating 512 MiB of
anonymous memory exited with 137 and `OOMKilled: true` on a machine with 15 GiB. The same container could
read 512 MiB of files without any OOM, because page cache is reclaimable. I would confirm with the pod
status and `memory.events`, then size the limit from peak working set and configure the runtime (JVM
heap, Go `GOMEMLIMIT`) from it.

**Follow-up chain.**

1. *How is that different from eviction?* Eviction is the kubelet acting on node pressure; the pod shows
   `Evicted`.
2. *Why did the dashboard show 60%?* Sampling hides spikes; and usage includes cache, working set does not.

**Weak answer and red flags.** "The node ran out of memory."

**Chapter:** [A3](../01-foundations/03-memory.md#the-oom-killer).

</details>

---

### LIN-09 What is the difference between VSZ, RSS, PSS and working set?

`SRE · senior · memory`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Which number answers which question.

**Strong spoken answer.** VSZ is the virtual address space a process has reserved; it costs nothing until
pages are touched, so in a lab a 1 GiB reservation had 9 MB of RSS. RSS is the pages currently in RAM
for the process, including shared ones, so summing RSS over processes double-counts: two processes
reading the same 100 MiB file each showed about 110 MB RSS but 55 MB PSS. PSS divides shared pages
among their users and adds up correctly. Working set is the Kubernetes and cAdvisor figure: cgroup usage
minus inactive file cache, an estimate of what cannot easily be reclaimed; the kubelet's eviction and
`kubectl top` use it. For limits and alerts I use working set; for per-process accounting, PSS.

**Follow-up chain.**

1. *What is USS?* Pages private to the process: what killing it would free.
2. *Why is cgroup usage near the limit not alarming?* It includes reclaimable page cache.

**Weak answer and red flags.** "RSS is how much memory the process uses."

**Chapter:** [A3](../01-foundations/03-memory.md#rss-pss-and-shared-memory).

</details>

---

### LIN-10 How does the OOM killer choose which process to kill?

`SRE, Platform · senior · memory`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Badness, `oom_score_adj`, and how Kubernetes uses them.

**Strong spoken answer.** Among the processes in the cgroup that hit its limit, or the whole machine for
a global OOM, the kernel computes a badness from each process's memory (resident pages, swap and page
tables) plus `oom_score_adj` (−1000 to 1000) scaled so that 1000 is worth the whole limit, and kills the
highest; −1000 exempts a process. In a lab with a 140 MiB and a 100 MiB process under a 300 MiB limit, the larger one died; with
`oom_score_adj` 1000 on the smaller, it died instead and freed enough. Kubernetes sets the adjustment by
QoS class (BestEffort 1000, Guaranteed −997), so BestEffort pods die first under node pressure, and since
1.28 kills all processes of a container together with `memory.oom.group` on cgroup v2.

**Follow-up chain.**

1. *Where do you see the decision?* The kernel log's OOM report, and `oom_kill` in `memory.events`.
2. *Can you protect a critical host daemon?* A negative `oom_score_adj`, down to −1000.

**Weak answer and red flags.** "It kills the process that allocated last."

**Chapter:** [A3](../01-foundations/03-memory.md#the-oom-killer).

</details>

---

### LIN-11 What is a container, in kernel terms, and what does it not isolate?

`Platform, SRE, Security · fundamental · namespaces, cgroups`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Knowing the building blocks and their limits.

**Strong spoken answer.** A container is a process on the host kernel with its own namespaces (what it
sees: mounts, hostname, IPC, PIDs, network, users, cgroup path, clock offsets), a cgroup (what it may
use), an image's files as its root, and a security profile. In a lab, `unshare` plus `chroot` into
busybox gave a shell with its own hostname, PID 1 and only a loopback interface. What it does not
isolate: the kernel and its version, global state such as `/proc/meminfo`, load average and `vm.*`
sysctls, which read identically inside and out, the wall clock, and resource use, which only cgroups
limit. A kernel bug is therefore a container escape, which is why untrusted code runs in sandboxed
runtimes with their own kernel.

**Follow-up chain.**

1. *What are user namespaces for?* Mapping root inside to an unprivileged user outside.
2. *Which namespaces does a pod share?* Network, IPC and UTS (PID optionally, user with `hostUsers:
   false`), held by the pause container with containerd.

**Weak answer and red flags.** "A lightweight VM with its own kernel."

**Chapter:** [A4](../01-foundations/04-cgroups-namespaces.md#what-namespaces-do-not-isolate).

</details>

---

### LIN-12 memory.max versus memory.high: what happens when a container crosses each?

`Platform, SRE · senior · cgroups, memory`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** cgroup v2 memory control and its failure modes.

**Strong spoken answer.** At `memory.max` the kernel reclaims, and if that cannot free enough the OOM
killer kills a process: in a lab, a process allocating 80 MiB under a 64 MiB `memory.max` was OOM-killed
with 137. Above `memory.high`, each return to user space triggers reclaim and then a sleep of up to 2
seconds, but never an OOM kill. With page cache to drop or swap to use, that smooths bursts.
With nothing reclaimable it is a near hang: the same allocation under a 64 MiB `memory.high` and no swap
was still unfinished after 60 seconds, after 973 reclaim attempts, with memory pressure near 100%. So I always set
`memory.max`, and use `memory.high` below it only with pressure monitoring.

**Follow-up chain.**

1. *Does Kubernetes set memory.high?* Only with the MemoryQoS feature (not GA) and a throttling factor
   configured.
2. *How would you notice the stall?* `memory.events` `high`, and `memory.pressure`.

**Weak answer and red flags.** "memory.high is a warning threshold."

**Chapter:** [A4](../01-foundations/04-cgroups-namespaces.md#limits-measured).

</details>

---

### LIN-13 What changed from cgroup v1 to v2, and why does Kubernetes care?

`Platform · senior · cgroups, Kubernetes`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The structural change and its consequences.

**Strong spoken answer.** v1 had several hierarchies, each with one or a few controllers, so a process could sit in different
groups for CPU and memory and controllers could not cooperate. v2 has one tree, controllers handed down
through `cgroup.subtree_control`, and processes only in leaf cgroups (enabling controllers with processes
present fails with EBUSY, as I saw building one by hand). New in v2: `memory.high`, `low` and `min`;
pressure stall information per cgroup; writeback charged to the right cgroup so I/O limits work; and safe
delegation for rootless containers. Kubernetes builds swap support, OOM group kills, per-pod pressure and
memory QoS on these, and since 1.35 the kubelet refuses v1 by default. Migration risks: tools and runtimes
that read v1 files, and cgroup driver mismatches with older runtimes (newer ones report their driver over CRI).

**Follow-up chain.**

1. *How do you tell which a node uses?* `stat -fc %T /sys/fs/cgroup` prints `cgroup2fs` for v2.
2. *Why the systemd driver?* One manager of the cgroup tree on systemd hosts.

**Weak answer and red flags.** "v2 is faster."

**Chapter:** [A4](../01-foundations/04-cgroups-namespaces.md#cgroup-v1-versus-v2-and-why-kubernetes-cares).

</details>

---

### LIN-14 What can root inside a default container do, and how do you take that away?

`Security, Platform · fundamental · capabilities`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Capabilities and container defaults.

**Strong spoken answer.** Root's power is split into about 40 capabilities. A default Docker container's
root holds 14, including `CAP_DAC_OVERRIDE`, `CAP_CHOWN`, `CAP_SETUID`, `CAP_NET_RAW` and
`CAP_NET_BIND_SERVICE`, but not `NET_ADMIN`, `SYS_ADMIN` or `SYS_MODULE`: in a lab, creating a network
interface failed with EPERM until `NET_ADMIN` was added, and mounting a tmpfs worked only with
`SYS_ADMIN`. To take it
away: run as a non-root user (user 1000 had no effective capabilities), drop all capabilities so even the
bounding set is empty, set `no_new_privs` so setuid binaries cannot raise it again, and keep the
runtime's seccomp profile. In Kubernetes that is `runAsNonRoot`, `capabilities.drop: [ALL]`,
`allowPrivilegeEscalation: false` and `seccompProfile: RuntimeDefault`.

**Follow-up chain.**

1. *Why is SYS_ADMIN dangerous?* It gates mounts and many administrative calls; close to full root.
2. *Do you need root for port 80?* Not in Docker containers or with containerd 2.0+:
   `ip_unprivileged_port_start` is 0.

**Weak answer and red flags.** "Root in a container is the same as root on the host."

**Chapter:** [A5](../01-foundations/05-capabilities-seccomp-lsm.md#capability-sets).

</details>

---

### LIN-15 What does seccomp do, and how is it different from capabilities?

`Security, Platform · senior · seccomp`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Two different layers of restriction.

**Strong spoken answer.** Capabilities gate privileged operations: the kernel checks one before, say,
configuring an interface. Seccomp filters system calls themselves, privileged or not: a BPF program sees
each call and its arguments and allows it, returns an error, or kills the process. Docker's default
profile disables around 44 rarely needed and often abused calls, several of them allowed back only with
the matching capability (module loading with `SYS_MODULE`, namespace and mount calls with `SYS_ADMIN`),
some, like the keyring calls, always; in a lab, `unshare --user` failed under the default
profile and worked with seccomp off, a custom profile made `mkdir` return EPERM even for root, and a kill
rule on `uname` ended the process with SIGSYS, exit 159. Seccomp reduces kernel attack surface; most
kernel exploits need some obscure system call. In Kubernetes, pods are unconfined unless they set
`RuntimeDefault` or the kubelet's `seccompDefault` is on.

**Follow-up chain.**

1. *How do you tell a seccomp denial from a permission error?* Same call works without the profile in a
   test; audit logs; exit 159 for kill actions.
2. *Custom profiles?* Lower attack surface, but they break on new code paths and runtime upgrades.

**Weak answer and red flags.** "Seccomp is a firewall for containers."

**Chapter:** [A5](../01-foundations/05-capabilities-seccomp-lsm.md#seccomp-filtering-system-calls).

</details>

---

### LIN-16 What is no_new_privs, and what attack does it stop?

`Security · senior · privilege escalation`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Privilege escalation through exec.

**Strong spoken answer.** A per-process flag, inherited by children and impossible to clear, that makes
`exec` ignore setuid and setgid bits and file capabilities. It stops a compromised non-root process from
becoming root by running a setuid-root binary: in a lab, user 1000 running a setuid copy of `id` got
`euid=0`, and with `no-new-privileges` it stayed 1000. Kubernetes sets it with
`allowPrivilegeEscalation: false`, required by the restricted Pod Security Standard (it is always true for
privileged containers and those with `CAP_SYS_ADMIN`). It is also required
before an unprivileged process can install a seccomp filter.

**Follow-up chain.**

1. *Is dropping all capabilities enough?* It empties the bounding set, so a setuid binary gives euid 0
   without capabilities, which still owns root's files; set both.
2. *What else helps?* Images without setuid binaries.

**Weak answer and red flags.** "It prevents running as root."

**Chapter:** [A5](../01-foundations/05-capabilities-seccomp-lsm.md#no_new_privs).

</details>

---

### LIN-17 What is the difference between Requires= and After= in systemd?

`SRE, Platform · fundamental · systemd`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Dependency versus ordering, the most common unit-file bug.

**Strong spoken answer.** `Requires=` and `Wants=` decide which units are started together;
`After=` and `Before=` decide the order. Without an ordering directive, required units start in
parallel. In a lab, an app that required a slow two-second dependency but had no `After=` started two
seconds before the dependency was done; with `After=` it started 40 ms after. `Requires=` also stops the
unit when the dependency is explicitly stopped, and blocks its start when the dependency fails (only
together with `After=`); `Wants=` does neither. Ordering waits only until
the other unit counts as started, so the dependency's `Type=` matters: `notify` waits for readiness,
`simple` only for the fork. For working network connectivity, order after `network-online.target`.

**Follow-up chain.**

1. *What does BindsTo= add?* The unit also stops if the other goes away unexpectedly.
2. *How do you see the result?* `systemctl list-dependencies`, `systemd-analyze critical-chain`.

**Weak answer and red flags.** "Requires makes it start after the other one."

**Chapter:** [A6](../01-foundations/06-systemd-boot.md#dependencies-are-not-ordering).

</details>

---

### LIN-18 A service keeps crashing and then systemd stops restarting it. What happened?

`SRE · senior · systemd`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Restart policy and start limits.

**Strong spoken answer.** `Restart=on-failure` restarts the service after `RestartSec=`, but each unit
has a start limit (by default 5 starts in 10 seconds, set with `StartLimitBurst=` and
`StartLimitIntervalSec=`). Once it is exceeded, systemd refuses further starts with "Start request
repeated too quickly" and leaves the unit failed until `systemctl reset-failed` or the interval passes.
In a lab, a unit that crashed at once with a limit of 3 starts in 20 seconds was started three times and
then left failed. I read `journalctl -u <unit>` for the crash reason, fix it, reset and start. For
services that must recover by themselves, I use a delay and back-off; critical node agents such as the
packaged kubelet unit go further and disable the limit (`StartLimitInterval=0`, `RestartSec=10`). Note that
systemd may still report `Result=exit-code`, so the journal message is the reliable sign.

**Follow-up chain.**

1. *Why have a limit at all?* To stop a hot loop from burning CPU and filling the journal.
2. *How do you alert on it?* Failed units in monitoring.

**Weak answer and red flags.** "systemd restarts services forever."

**Chapter:** [A6](../01-foundations/06-systemd-boot.md#restarts-and-start-limits).

</details>

---

### LIN-19 How do you find out why a Linux server boots slowly?

`SRE · senior · boot`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Knowing the boot stages and the right tool.

**Strong spoken answer.** `systemd-analyze` splits boot time into firmware, loader, kernel, initrd and
userspace, which tells me where to look. If it is userspace, `systemd-analyze critical-chain` shows the
chain of units that actually determined when the default target was reached; `blame` lists units by
duration but includes ones that ran in parallel and did not matter. Usual culprits: a wait for the
network (`systemd-networkd-wait-online` or `NetworkManager-wait-online`) that a service pulled in through
`network-online.target`, a slow or failing mount or `fsck`, a device that times out, or a service with a
long `TimeoutStartSec`. In firmware or kernel time the causes are hardware initialisation, PXE attempts or
missing drivers in the initramfs.

**Follow-up chain.**

1. *Where do you see what happened during the previous boot?* `journalctl -b -1`, if the journal is persistent.
2. *Why does node boot time matter for Kubernetes?* Autoscaling waits for nodes to become Ready.

**Weak answer and red flags.** "Look at dmesg."

**Chapter:** [A6](../01-foundations/06-systemd-boot.md#units-targets-and-the-boot).

</details>

---

### LIN-20 The disk is full according to df, but du finds much less. What is going on?

`SRE · fundamental · filesystems`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Inodes, names and open file descriptors.

**Strong spoken answer.** `du` sums files it can reach through directory names; `df` reports blocks the
file system has allocated. A file deleted while a process still has it open has no name, so `du` misses
it, but its blocks stay allocated until the last descriptor closes. In a lab, a deleted 200 MiB log held
open by a process left `du` at 1 MiB and `df` at 201 MiB. I find such files with `lsof +L1` or `(deleted)`
entries in `/proc/*/fd`, then restart or signal the process to reopen its logs, or truncate the file
through `/proc/<pid>/fd/<n>`, which freed the space immediately in the lab. Other causes: files hidden under
a mount point, and `du` not crossing mounts.

**Follow-up chain.**

1. *How do you stop it recurring?* Rotation that reopens logs on a signal, `copytruncate`, or logs to stdout.
2. *Why does truncation not break the process?* The descriptor stays valid; only the data goes. A writer
   without `O_APPEND` continues at its old offset, so the file becomes sparse.

**Weak answer and red flags.** "Run fsck."

**Chapter:** [A7](../01-foundations/07-filesystems-io.md#df-and-du-disagree-deleted-files-that-are-still-open).

</details>

---

### LIN-21 What does fsync guarantee, and what does it cost?

`SRE, Platform · senior · I/O, durability`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The write path and durability.

**Strong spoken answer.** A successful `write()` means the data is in the page cache, not on disk; the
kernel writes it back later. `fsync` writes the file's dirty data and metadata, asks the device to flush
its volatile cache, and waits. In a lab, 2,000 small writes took 3 ms without it and 8.6 s with an
`fsync` after each, 4.3 ms per call, which is why databases batch commits. It covers one file: a new or
renamed file's name lives in the directory, which needs its own `fsync` (write temp, fsync, rename, fsync
directory). If writeback fails, the error may be reported only once, so PostgreSQL treats an `fsync`
failure as fatal. And it depends on storage that honours flushes.

**Follow-up chain.**

1. *fdatasync?* Skips metadata not needed to read the data back.
2. *O_DIRECT?* Bypasses the page cache, not the device cache; still needs a flush for durability.

**Weak answer and red flags.** "fsync writes the file to disk immediately and that is all."

**Chapter:** [A7](../01-foundations/07-filesystems-io.md#the-write-path-page-cache-dirty-pages-and-fsync).

</details>

---

### LIN-22 How do you read iostat -x to decide whether a disk is the bottleneck?

`SRE · senior · I/O`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Which columns mean what, and the `%util` trap.

**Strong spoken answer.** `r/s` and `w/s` are IOPS, `rkB/s` and `wkB/s` throughput, `r_await` and
`w_await` the average time per request including time queued in the kernel, and `aqu-sz` the average
number of requests in the queue or in service, which by Little's law is IOPS times await. `%util` is only
the share of time with at least one request in flight: on SSDs, NVMe and cloud volumes that serve many
requests in parallel it says little. In a lab, `%util` was 91% with one request in flight and 100% while IOPS
grew about 40-fold at queue depth 32, and IOPS times latency matched the requests in flight at both
depths. A disk is the bottleneck when latency rises with load while IOPS or
throughput flatten, typically at the device's or cloud volume's published limits.

**Follow-up chain.**

1. *What happens at a cloud volume's IOPS cap?* IOPS flat at the cap, await and queue growing.
2. *Why does queue depth raise IOPS?* Parallel devices need several requests in flight to use their internal
   parallelism.

**Weak answer and red flags.** "100% util means the disk is saturated."

**Chapter:** [A7](../01-foundations/07-filesystems-io.md#reading-iostat-x-and-queue-depth).

</details>

---

### LIN-23 A process is stuck and its logs say nothing useful. How do you find out what it is doing?

`SRE · fundamental · performance tools`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Knowing what each tool shows and what it costs.

**Strong spoken answer.** First the cheap views: `ps -o stat,wchan` for its state and where in the kernel
it sleeps, `/proc/<pid>/stack` as root, `ls -l /proc/<pid>/fd` for open files and sockets, and `ss -tp` for
its connections. Then, because it is already broken, `strace -f -tt -T -p <pid>` to watch its system calls:
a process blocked in `read` on a socket, `futex` (a lock), or looping on `openat` returning `ENOENT` each
says something different. In a lab, a program that printed only "no configuration found" showed the two
paths it tried, both `ENOENT`. If it uses CPU instead of waiting, `perf top -p` or `perf record` shows
which functions.

**Follow-up chain.**

1. *Would you do that on a healthy, busy process?* No: strace stops it at every system call; in a lab it
   made a syscall-heavy workload 591 times slower. Use eBPF tools or `perf trace`.
2. *State `D` in ps?* Uninterruptible sleep, usually I/O; strace may show nothing until it returns, the
   kernel stack shows where.
3. *A Java or Python process?* The runtime's own tools (thread dumps, `py-spy`) show application frames.

**Weak answer and red flags.** "Restart it and add more logging."

**Chapter:** [A8](../01-foundations/08-performance-ebpf.md#strace-and-why-it-is-dangerous-in-production).

</details>

---

### LIN-24 What is eBPF, and why has it changed observability and networking?

`Platform, SRE · senior · eBPF`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The model (hooks, maps, verifier), not buzzwords.

**Strong spoken answer.** eBPF lets you load small programs into the kernel and attach them to events:
kernel functions, tracepoints, user-space functions, perf events and networking hooks such as XDP and tc.
Before loading, the verifier proves the program safe: it terminates, stays in bounds and reads arbitrary
memory only through safe helpers; then it is JIT-compiled. Programs keep results in maps that user space
reads. Two consequences. Observability: you can measure latency histograms, run-queue delay or
retransmits for the whole machine at little cost, because aggregation happens in the kernel; in a lab, a
count of every system call was within noise of the plain run where strace cost 591 times. Networking: tc and cgroup socket
programs (with XDP for early packet processing) replace long iptables chains, which is how Cilium can
replace kube-proxy for Kubernetes services and enforce network policy.

**Follow-up chain.**

1. *What does it need?* A recent kernel, BTF for portable programs, `CAP_BPF` and related capabilities
   (or `CAP_SYS_ADMIN`).
2. *Risks?* Privileged programs read kernel memory and other processes' data; verifier bugs have been
   exploited, so unprivileged eBPF is disabled by default.
3. *Is it free?* Per event it is cheap, but a probe on a very hot function or per-event output adds CPU.

**Weak answer and red flags.** "It is a kernel module." (Modules are not verified and can crash the kernel.)

**Chapter:** [A8](../01-foundations/08-performance-ebpf.md#ebpf-small-programs-inside-the-kernel).

</details>

---

### LIN-25 How would you measure a latency distribution inside the kernel, for example of disk I/O?

`SRE · senior · eBPF, latency`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Distributions rather than averages, and how eBPF tools build them.

**Strong spoken answer.** Use an eBPF tool: `biolatency` from bcc for block I/O, or bpftrace. The pattern
is the same for any operation: at the start event store a timestamp in a map keyed by the request or
thread, at the end event subtract it and add the difference to a histogram map, then print the histogram.
In a lab I did this for `clock_nanosleep` of a program alternating 3 and 10 ms sleeps, and the histogram
showed two separate peaks, 27 samples in about 2 to 4 ms and 27 in about 8 to 16 ms (bpftrace's `K` is 1,024; a few sleeps
started before the probe attached), which an average of about 6.5 ms would hide. `iostat` gives only averages per interval, so a bimodal disk (cache hits and misses, or a
noisy neighbour) needs the histogram.

**Follow-up chain.**

1. *Why power-of-two buckets?* Cheap to compute in the kernel and readable over many orders of magnitude.
2. *Other tools on the same pattern?* `runqlat` (scheduler delay), `tcprtt`, `funclatency`.
3. *Cost?* One map update per event; fine for disk I/O rates, measure first for millions per second.

**Weak answer and red flags.** "Look at average await in iostat."

**Chapter:** [A8](../01-foundations/08-performance-ebpf.md#ebpf-small-programs-inside-the-kernel).

</details>

---

### LIN-26 You raised the open-files limit in limits.conf, but the service still fails at 1024. Why?

`SRE, Platform · fundamental · limits`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Knowing that limits are inherited from whoever starts the process.

**Strong spoken answer.** `limits.conf` is applied by `pam_limits` when a session is opened through PAM,
such as an SSH login. A systemd service is started by systemd, not through a login, so it gets
`LimitNOFILE=` from its unit or systemd's default: since systemd 240, soft 1024 and hard 524288. The fix is
a drop-in (`systemctl edit <unit>`, `[Service] LimitNOFILE=65536`) and a restart, then I check the
running process in `/proc/<pid>/limits`, because that is the only place that shows what it really got.
Containers are the same story one level up: they inherit the runtime's limit, which with Docker 29 or
containerd 2.x on a systemd host is the same 1024 soft, unless `--ulimit` or the runtime's configuration
raises it. In a lab a process with
a soft limit of 64 failed after 61 files, since stdin, stdout and stderr already used three.

**Follow-up chain.**

1. *Could the program raise it itself?* Its soft limit up to the hard limit, yes; many servers do at
   startup. Not the hard limit, without `CAP_SYS_RESOURCE`.
2. *What else could cause "too many open files"?* Too few inotify instances
   (`fs.inotify.max_user_instances`) gives the same message (too few watches gives ENOSPC); `ENFILE` for the system-wide `fs.file-max`.
3. *How do you know it is a leak?* The descriptor count grows with time, not with load.

**Weak answer and red flags.** "Put `ulimit -n` in `.bashrc`."

**Chapter:** [A9](../01-foundations/09-sysctl-tuning.md#too-many-open-files-three-limits).

</details>

---

### LIN-27 What happens when the conntrack table fills up, and how do you size it?

`SRE, Network · senior · conntrack`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Stateful NAT and filtering as a finite resource.

**Strong spoken answer.** With NAT or stateful rules in use (Docker, kube-proxy in iptables or nftables
mode), the kernel keeps an entry per flow. When `nf_conntrack_count` reaches `nf_conntrack_max`, packets
that would create a new entry are dropped, so new connections fail at random while existing ones work;
`dmesg` shows "nf_conntrack: table full, dropping packet" and `conntrack -S` shows drops. The maximum's value is
global and set from the initial namespace (in a lab it was read-only inside a container), but it is checked
against each namespace's own count; timeouts are per namespace, and all share one table's memory. For other
namespaces the message reads "table full in netns N".
Sizing: peak flows times their lifetime, with headroom; each entry costs about 300 bytes. Lifetimes are
set by timeouts: the default TCP established timeout is 5 days, kube-proxy lowers it to 24 hours and
sizes the table per CPU. Short UDP flows such as DNS fill it fastest, which NodeLocal DNSCache reduces.

**Follow-up chain.**

1. *Why might `conntrack -C` mislead?* Expired entries stay counted until garbage collection or a lookup
   frees them; in one lab run the count stayed at 200 with every entry expired.
2. *Can you avoid conntrack?* `notrack` rules for traffic that needs no NAT or state, or a data path
   that does not use it.
3. *What to alert on?* `node_nf_conntrack_entries` divided by `node_nf_conntrack_entries_limit`.

**Weak answer and red flags.** "Restart the node."

**Chapter:** [A9](../01-foundations/09-sysctl-tuning.md#connection-tracking).

</details>

---

### LIN-28 Which kernel settings would you review on a new high-traffic proxy host, and why?

`SRE, Platform · staff · tuning`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Tuning with a reason for each value, not a copied list.

**Strong spoken answer.** Only the limits a proxy actually hits, each with the counter that proves it.
File descriptors: two per proxied connection, so `LimitNOFILE` well above peak connections times two, and
`fs.file-max` above the sum. Accept queues: `somaxconn` and the proxy's own backlog together, watched
with `ListenOverflows`. Ephemeral ports toward upstreams: connection reuse first, then a wider
`ip_local_port_range` with `ip_local_reserved_ports` for listeners, watching `TIME_WAIT` and errors per
upstream address. Conntrack, if the host does NAT or stateful filtering: size and timeouts, or `notrack`
for proxied traffic. Socket buffers for long-distance clients, if measurements show window-limited
transfers. Each value goes into the host image with its reason and an alert on usage relative to the limit;
anything I cannot justify with a metric stays at the default.

**Follow-up chain.**

1. *What would you not change?* Values from tuning blogs with no measured problem; `tcp_tw_recycle` no
   longer exists.
2. *How do you test a change?* Load test to the old failure point, compare counters and latency.
3. *In Kubernetes?* Namespaced values per pod where allowed; global ones in the node image.

**Weak answer and red flags.** A long list of sysctls with no reasons.

**Chapter:** [A9](../01-foundations/09-sysctl-tuning.md).

</details>
