# A4 cgroups v2 and namespaces

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-11-17
**Prerequisites:** [A1](01-processes-signals.md) to [A3](03-memory.md). This chapter builds a container by
hand; [A5](05-capabilities-seccomp-lsm.md) adds the security layers (capabilities, seccomp, LSMs).

**Progress**

- [ ] I can name the namespaces and what each one isolates, and what none of them isolates
- [ ] I can create a cgroup by hand, enable controllers and put a process in it
- [ ] I can explain memory.max vs memory.high, cpu.max and pids.max from measurements
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

"A container is a lightweight VM" is the misconception that causes the most damage: people expect a
separate kernel, separate memory accounting in `free`, and isolation they do not get. A container is an
ordinary Linux process with a different *view* of some kernel resources (namespaces), *limits* on others
(cgroups), and a different root filesystem. Knowing which is which explains noisy neighbours, container
escapes, why `free` lies, and why Kubernetes cared so much about moving to cgroup v2.

## Mental model

Three kernel features make a container, and none of them is called "container":

- **Namespaces** change what a process can *see*: its own process IDs, hostname, network interfaces,
  mount table, IPC objects, user IDs, cgroup path, and (optionally) clock offsets.
- **cgroups** (control groups) change what a group of processes can *use*: CPU time, memory, number of
  tasks, I/O bandwidth, and they account for all of it.
- A **root filesystem** (`chroot` or, properly, `pivot_root` into an image's files) changes what it can
  *find* on disk.

Container runtimes (runc, crun) set all three up and add security restrictions
([A5](05-capabilities-seccomp-lsm.md)), then exec the image's command. Everything else, including the kernel, is shared with every other container on
the host.

The lab builds a container by hand in a privileged Docker container: it exports busybox's files from
Docker, then uses `unshare`, `chroot` and the cgroup filesystem directly. Every output below is from the
tested run (Linux 6.18, util-linux 2.41).

## How it actually works

### A container from scratch

```bash
unshare --pid --fork --mount --uts --net --ipc --mount-proc=/rootfs/proc chroot /rootfs /bin/sh /inside.sh
```

Real output from inside:

```text
  hostname:      handmade
  PID of shell:  1
  processes:      1 sh; 4 sh; 5 ps; 6 tail; 7 tr; 8 tr;
  interfaces:    lo
  root files:    bin dev etc home inside.sh lib lib64 proc root sys tmp usr var
  os-release:    none / busybox v1.37.0
  outside, hostname is still: 130df0b66e56
```

One command gave a process its own hostname (UTS namespace), its own process tree where it is PID 1
(PID namespace, with a fresh `/proc` mounted for it), a network stack with only a loopback interface
(network namespace), its own mounts and IPC objects, and busybox's files as `/`. Nothing else is needed
for something that behaves like a container; a runtime adds the image layers, networking, cgroups and
security profile. (The lab uses `chroot` for brevity; runtimes use `pivot_root` and unmount the old
root, because a process with `CAP_SYS_CHROOT` can climb out of a plain `chroot`.)

### The namespaces

| Namespace | Isolates | Notes |
|---|---|---|
| `mnt` | mount table | the first namespace (2002); `pivot_root` makes the image the root |
| `uts` | hostname, domain name | |
| `ipc` | System V IPC, POSIX message queues | |
| `pid` | process IDs | first process is PID 1 with init duties ([A1](01-processes-signals.md)); nested |
| `net` | interfaces, routes, firewall rules, sockets, many `net.*` sysctls | veth pairs connect it out ([A10](10-ip-routing-nat.md)) |
| `user` | user and group IDs, capabilities | root inside can map to an unprivileged user outside |
| `cgroup` | the view of the cgroup tree | the container sees its own cgroup as `/` |
| `time` | offsets for monotonic and boot-time clocks | not the wall clock; used for checkpoint and restore |

A process's namespaces are links in `/proc/<pid>/ns`; two processes share a namespace when the inode
numbers match:

```text
  uts  this shell uts:[4026533408]        unshared sleep uts:[4026533484]
  net  this shell net:[4026533412]        unshared sleep net:[4026533485]
  mnt  this shell mnt:[4026533407]        unshared sleep mnt:[4026533407]
  pid  this shell pid:[4026533410]        unshared sleep pid:[4026533410]
```

`nsenter -t <pid> -n` (or `-a`) runs a command inside another process's namespaces: that is how you run
`tcpdump` or `ss` in a pod's network namespace from the node ([A17](17-packet-capture.md)). Kubernetes
pods are one set of namespaces (network, IPC, UTS, the user namespace with `hostUsers: false`, and
optionally PID) shared by several containers. With containerd a small "pause" container holds them open;
CRI-O pins them without one by default.

### What namespaces do not isolate

```text
                               outside            inside the handmade container
  kernel version (uname -r)    6.18.58.1-microsoft-standard-WSL2 6.18.58.1-microsoft-standard-WSL2
  /proc/loadavg (1 min)        1.19               1.19
  vm.swappiness (a global sysctl) 60                 60
  MemTotal (/proc/meminfo)     16221368 kB        16221368 kB
  clock (date +%s)             1794935558         1794935558
```

There is one kernel. Namespaces change views; they do not create a second kernel, so these are shared:

- **The kernel itself**: its version, modules, bugs. A kernel vulnerability is a container escape, which
  is why multi-tenant platforms that run untrusted code use a separate kernel per workload (gVisor's
  user-space kernel, Kata Containers or Firecracker micro-VMs).
- **Global resources and their figures**: `/proc/meminfo`, `/proc/loadavg`, `/proc/cpuinfo` and CPU
  count, and global sysctls (`vm.*`, most `kernel.*`). Namespaced sysctls can be set per pod: many `net.*`
  ones (network namespace) and the IPC ones (`kernel.shm*`, `kernel.msg*`, `kernel.sem`, `fs.mqueue.*`). This is why `free`, `top` and load average mislead inside containers ([A2](02-cpu-scheduling.md), [A3](03-memory.md)).
- **The wall clock**: the time namespace only offsets monotonic and boot-time clocks.
- **The kernel log**: `dmesg` is global (access is restricted by `kernel.dmesg_restrict` and
  `CAP_SYSLOG`, not namespaced).
- **Devices**: access to `/dev` entries is controlled separately (the runtime's device rules, an eBPF
  program in cgroup v2), not by namespaces.
- **Resource use**: namespaces limit nothing. Limits are cgroups.

### User namespaces

A user namespace maps user IDs inside to different IDs outside: UID 0 inside can be, say, UID 100000 on
the host. The process is root for everything inside its own namespaces (it can configure its network,
change its hostname, and mount file systems that allow it, such as proc, tmpfs and overlayfs) but an
unprivileged user towards the rest of the system, so a container escape lands as the mapped unprivileged
UID. Rootless Docker and Podman use them; Kubernetes supports them per pod with `hostUsers: false` (GA in
1.36; it needs ID-mapped mount support in the kernel and runtime, and cannot be combined with host
network, PID or IPC namespaces). They do not protect against kernel bugs. The catch is file ownership: files on volumes must make sense under the mapping,
which modern kernels solve with ID-mapped mounts.

### cgroup v2: one tree, controllers handed down

cgroup v2 is a single hierarchy mounted at `/sys/fs/cgroup`. Each directory is a cgroup; a process
belongs to exactly one (listed in `cgroup.procs`). Controllers (`cpu`, `memory`, `io`, `pids`, ...)
are switched on for a cgroup's children by writing to its `cgroup.subtree_control`. The lab tried that
directly:

```text
  available controllers: cpuset cpu io memory hugetlb pids rdma
  enabling controllers for children while processes sit in this cgroup: ... write error: Device or resource busy
  after moving every process into a leaf cgroup: cpu memory pids
```

That is the **no internal processes** rule: a cgroup other than the real root cannot both contain
processes and give *domain* controllers (memory, io, ...) to its children; the reverse also fails, moving
a process into a cgroup whose children already have them. (Threaded controllers such as `cpu`, `cpuset`
and `pids` are exempt inside threaded subtrees.) The lab's `/sys/fs/cgroup` looked like the root but, with
`--cgroupns=private`, was the container's own cgroup, so the rule applied. Processes live in leaves;
inner nodes only divide resources. The runtime and systemd organise the tree that way; when you build
cgroups by hand you meet the rule as `EBUSY`. On a systemd host, ask systemd instead of writing under its
tree: `systemd-run --scope -p MemoryMax=64M -p TasksMax=20 cmd`, or `Delegate=yes` for a service that
manages its own subtree.

Creating a limited group and running a command in it is then just files:

```bash
mkdir /sys/fs/cgroup/demo
echo 20 > /sys/fs/cgroup/demo/pids.max
echo "20000 100000" > /sys/fs/cgroup/demo/cpu.max
echo $$ > /sys/fs/cgroup/demo/cgroup.procs     # this shell and its future children are now in demo
```

### Limits, measured

**pids.max** stops fork bombs and thread leaks. A loop that tried to start 40 background processes
under a limit of 20:

```text
  sh: 0: Cannot fork
  pids.events: max 1
```

**cpu.max** caps CPU time per period ([A2](02-cpu-scheduling.md)): with `20000 100000`, a process
spinning for 3 s of wall time got 0.61 s of CPU, about 20%.

**memory.max** against **memory.high**, each 64 MiB, with no swap, for a process allocating 80 MiB
(0.02 s with no limit):

```text
  memory.max = 64 MiB, 80 MiB:
    exit status 137; memory.events: max 36 oom_kill 1
  memory.high = 64 MiB (no max), 80 MiB, stopped after 60 s if still running:
    exit status 124 after 60.0 s; memory.events: high 973 oom_kill 0
    memory.current 0 MiB at the end; memory.pressure: some avg10=98.74 avg60=62.38 avg300=18.36 total=59914206
```

Over `memory.max`, the OOM killer ended it (137). Over `memory.high`, the kernel throttled it
instead: each time it returned to user space above the boundary, the kernel tried to reclaim (up to 16
attempts; the `high` counter, 973, counts those attempts) and then put it to sleep for a penalty of up to
2 seconds. With nothing reclaimable (anonymous memory, no swap) it never finished, was never killed, and
was still stalled when `timeout` stopped it after 60 s; memory pressure showed a task stalled 99% of the
time (`total` almost 60 s). (`memory.current` read 0 only because it was read after the process had
exited.) `memory.high` is a throttle, not a limit: it buys time
when there is cache to reclaim or swap to use, and turns into a near hang when there is not. Use it below
`memory.max`, never instead of it, and alert on memory pressure.

### cgroup v1 versus v2, and why Kubernetes cares

cgroup v1 had several hierarchies, each with one or a few controllers (for example `cpu,cpuacct`), so a
process could be in different groups for CPU and memory, and controllers could not cooperate. v2's single tree fixes that and adds what v1 lacked:

- **`memory.high`, `memory.low`, `memory.min`** for graded memory control (v1 had only a hard limit and
  a rarely useful soft limit).
- **Pressure stall information** per cgroup (`cpu.pressure`, `memory.pressure`, `io.pressure`).
- **Correct accounting of buffered writes** to the cgroup that dirtied the pages, so `io.max` can limit
  writeback, which v1 could not.
- **Safe delegation** of a subtree to an unprivileged user (rootless containers), and eBPF-based device
  control.

Kubernetes depends on these for swap support, per-pod pressure metrics, OOM group kills
(`memory.oom.group`, with a kubelet option `singleProcessOOMKill` to opt out) and the MemoryQoS feature
(not GA). Since 1.35 the kubelet refuses to start on cgroup v1 nodes by default (`failCgroupV1: true`),
and the opt-out is planned for removal. Practical details: there must be one manager of the tree (the
`systemd` **cgroup driver** on systemd hosts); since 1.34 the kubelet asks the runtime which driver it
uses over CRI (containerd 2.0 and later, CRI-O), so mismatches now mainly affect older runtimes. And names
changed: `cpu.shares` (2 to 262,144, default 1024) became `cpu.weight` (1 to 10,000, default 100) with a
runtime-specific conversion ([A2](02-cpu-scheduling.md)), `cpu.cfs_quota_us` and `cpu.cfs_period_us`
became `cpu.max`, `memory.limit_in_bytes` became `memory.max`, which breaks tools and runtimes that read
v1 files.

Two more v2 files worth knowing: `cgroup.freeze` stops every task in a subtree (pausing a container) and
`cgroup.kill` (Linux 5.14) kills them all at once.

## Hands-on

```bash
bash labs/01-linux-internals/run-a4.sh      # about 2 minutes; pulls busybox:1.37.0 once
```

Commands to know:

```bash
lsns                                             # all namespaces and the processes in them
ls -l /proc/<pid>/ns                              # a process's namespace IDs
nsenter -t <pid> -n ip addr                       # run a command in a process's network namespace
unshare --pid --fork --mount-proc --uts --net bash   # a quick namespace sandbox (as root)
cat /proc/<pid>/cgroup                           # which cgroup a process is in (one line on v2)
systemd-cgls; systemd-cgtop                       # the tree and live usage, from systemd
cat /sys/fs/cgroup/<path>/{cgroup.controllers,cgroup.subtree_control,cgroup.procs}
stat -fc %T /sys/fs/cgroup                        # cgroup2fs means v2
```

Break-it exercises (predict first; details on the [lab page](../labs/linux-internals.md)):

1. Leave out `--fork` from the `unshare --pid` command. What does `ps` show, and why?
2. Run the handmade container without `--net`. Can it see the outer interfaces?
3. Set `memory.high` to 64 MiB but allow 512 MiB of swap (`memory.swap.max`), and repeat the 80 MiB
   allocation. How long does it take now?
4. Try to create a user namespace as an unprivileged user (`unshare --user --map-root-user id`). What
   are your IDs inside and outside?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| `free`/`top` inside a container show the host | `/proc/meminfo`, `/proc/loadavg` are not namespaced | Same values in every container | Read cgroup files; LXCFS if tools must see container values |
| Container escape through a kernel bug | One shared kernel | CVE affects the host kernel | Patch kernels; sandboxed runtimes (gVisor, Kata) for untrusted code |
| Process slow, not killed, memory near a threshold | `memory.high` throttling with nothing to reclaim | `memory.events` `high` rising; `memory.pressure` near 100% | Raise `memory.high`, add reclaimable headroom or swap, or rely on `memory.max` |
| "Cannot fork" / "Resource temporarily unavailable" | `pids.max` reached | `pids.events` `max` > 0 | Fix the leak; raise the limit |
| `EBUSY` writing `cgroup.subtree_control` | No internal processes rule | Processes in the parent cgroup | Move them into a leaf first |
| Kubelet will not start after an OS change | cgroup v1 host (`failCgroupV1`), or driver mismatch with an old runtime | Kubelet logs | cgroup v2; a runtime that reports its driver over CRI |
| Tool reports no limits inside a container | Reads v1 files on a v2 host | `stat -fc %T /sys/fs/cgroup` is `cgroup2fs` | Upgrade the tool or runtime |
| Debugging a pod's network from the node finds nothing | Wrong namespace | Interface names differ | `nsenter -t <pid> -n`, or an ephemeral debug container |

## Trade-offs and alternatives

- **Containers or VMs for isolation.** Containers share the kernel: fast to start, dense, efficient, and
  one kernel bug away from each other. VMs (and micro-VMs) have separate kernels: stronger isolation,
  more overhead. Default: containers for your own trusted workloads; sandboxed runtimes or VMs for
  untrusted code and hard multi-tenancy.
- **User namespaces or not.** They turn container root into an unprivileged host user, a large reduction
  in escape impact, at the cost of file-ownership complications on volumes. Default: enable where the
  platform supports it, starting with workloads that do not need host files.
- **`memory.high` or only `memory.max`.** A high mark gives early slowdown and reclaim before the kill;
  without reclaimable memory it can turn a quick OOM into a long stall. Default: `memory.max` always, a
  high mark only with pressure monitoring.

## Production concerns

- **cgroup v2 on every node**, with the `systemd` cgroup driver for kubelet and runtime.
- **`pids.max` per pod** (`podPidsLimit`) so one workload cannot exhaust the node.
- **Pressure metrics** (`cpu.pressure`, `memory.pressure`, `io.pressure`) collected per pod.
- **Kernel patching** treated as container security, because the kernel is the shared boundary.
- **Sandboxed runtime classes** (`RuntimeClass`) for untrusted workloads.

## Common misconceptions

- **"A container is a lightweight VM."** It is a process with namespaces and cgroups on the host kernel.
- **"Namespaces limit resources."** They change views; cgroups limit.
- **"Containers have their own kernel version."** `uname -r` is the host's.
- **"`memory.high` is a softer memory limit that never hurts."** With nothing to reclaim it stalled a
  process for a minute (until `timeout` stopped it).
- **"Root in a container is root on the host."** Without user namespaces, largely yes (restricted by
  capabilities and seccomp); with them, no.
- **"cgroup v1 and v2 are the same files with new names."** v2 is one tree with new rules and new
  features (pressure, graded memory control, writeback accounting).

## Interview section

### Say it out loud (about 60 seconds)

> A container is a process with namespaces, cgroups and its own root filesystem. Namespaces change what
> it sees: PIDs, hostname, network, mounts, IPC, users, its cgroup path; in a lab one unshare command
> gave a busybox shell its own hostname, PID 1 and a network with only loopback. They do not create a
> kernel: uname, /proc/meminfo, load average and global sysctls were identical inside and out, and a
> kernel bug is a container escape. cgroups limit and account: with pids.max at 20 a loop starting 40
> processes hit "Cannot fork", cpu.max held a spinner to 20% of a CPU, memory.max OOM-killed a process at
> 64 MiB, while memory.high at 64 MiB with nothing to reclaim left the same allocation unfinished after a
> minute without killing it. cgroup v2 is
> one tree, processes only in leaves, with pressure metrics and graded memory control, which is why
> Kubernetes moved to it.

### Fundamental

**Q1. What is a container, in kernel terms?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the building blocks.

**Strong answer.** A normal process on the host kernel, started with its own namespaces (mount, UTS,
IPC, PID, network, and optionally user, cgroup and time), placed in a cgroup that limits and accounts for
its CPU, memory, tasks and I/O, with an image's files as its root filesystem, and restricted by
capabilities, seccomp and an LSM profile. In a lab, `unshare` plus `chroot` into busybox's files was
enough to get a shell that saw its own hostname, was PID 1, and had only a loopback interface. The
runtime does the same plus image layers, networking and limits, using `pivot_root` rather than `chroot`.

**Follow-ups.** *How do you enter a container's network namespace from the host?* `nsenter -t <pid> -n`.
*What keeps a pod's namespaces alive?* The pause container with containerd; CRI-O pins them without one.

**Weak answer:** "A lightweight virtual machine."

</details>

**Q2. What do namespaces not isolate?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the limits of container isolation.

**Strong answer.** The kernel: every container runs on the host's, so a kernel vulnerability affects all
of them. Global kernel state and its reports: `/proc/meminfo`, `/proc/loadavg`, CPU information, global
sysctls such as `vm.swappiness`, and the wall clock; in a lab all of these read the same inside a
handmade container as outside. Device access, which is controlled separately. And resource use:
namespaces limit nothing, cgroups do. That is why tools like `free` mislead inside containers and why
untrusted code goes into sandboxed runtimes with their own kernel.

**Follow-ups.** *Which sysctls can be set per pod?* Namespaced ones: many `net.*` and the IPC
`kernel.shm*`, `kernel.msg*`, `kernel.sem` and `fs.mqueue.*`. *What does the time
namespace isolate?* Offsets for monotonic and boot-time clocks, not wall time.

**Weak answer:** "Nothing, containers are fully isolated."

</details>

### Senior

**Q3. What is the difference between memory.max and memory.high, and when would you use each?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** cgroup v2 memory control in practice.

**Strong answer.** `memory.max` is the hard limit: reaching it triggers reclaim, then the OOM killer.
`memory.high` is a throttle: above it, the group's tasks are slowed down and forced to reclaim, but never
OOM-killed for it. If there is page cache to drop or swap to use, `memory.high` smooths bursts and gives
an early warning. If there is nothing reclaimable it can be worse than an OOM: in a lab, a process
allocating 80 MiB under `memory.high` of 64 MiB, with no swap, ran 973 reclaim attempts, slept up to
2 seconds at a time, and was still unfinished after 60 seconds with memory pressure near 100%, where the
same allocation under `memory.max` was OOM-killed. So: always `memory.max`; `memory.high` somewhat below it only with pressure alerts.

**Follow-ups.** *How does Kubernetes use them?* `memory.max` from the limit; `memory.high` only with the
MemoryQoS feature (not GA) and a throttling factor configured. *What do `memory.low`/`min` do?* Protect a group's memory from
reclaim caused by others.

**Weak answer:** "memory.high is a soft limit that is always safe."

</details>

**Q4. Why did Kubernetes move to cgroup v2, and what breaks during the migration?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the v1 to v2 change and operational consequences.

**Strong answer.** v1 had a hierarchy per controller, so memory and CPU could not be managed together,
there was no graded memory control, no pressure metrics, and buffered writes were not charged to the
right group. v2 has one tree with processes only in leaves, `memory.high`/`low`/`min`, PSI per cgroup,
writeback accounting so `io.max` works, and safe delegation for rootless containers. Kubernetes uses
these for swap, OOM group kills, per-pod pressure and memory QoS. What breaks: tools and runtimes reading
v1 files (old JVMs that cannot see limits, monitoring agents), mismatched cgroup drivers with older
runtimes, and anything that assumed v1 paths. Since 1.35 the kubelet refuses v1 by default.

**Follow-ups.** *How do you check which version a node uses?* `stat -fc %T /sys/fs/cgroup`. *What is the
no internal processes rule?* Processes only in leaves; enabling controllers otherwise fails with EBUSY.

**Weak answer:** "v2 is just newer."

</details>

### Staff

**Q5. A team wants to run customer-supplied code on your Kubernetes platform. What isolation do you
need?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** threat model and layers.

**Strong answer.** Shared-kernel containers are not enough for hostile code, because any kernel bug is
an escape and namespaces leave global state visible. I would run it in a sandboxed `RuntimeClass` with
its own kernel boundary (gVisor or Kata/Firecracker micro-VMs), on dedicated node pools with taints. On
top: user namespaces so root inside is an unprivileged UID outside, no privileged containers or host mounts, a strict
seccomp profile and dropped capabilities, read-only root filesystems, network policies with default
deny and egress control, strict cgroup limits on CPU, memory and pids, and no service-account tokens
or cloud credentials reachable. Monitoring for abuse (crypto-mining shows as CPU pressure), and fast
kernel patching for the nodes anyway.

**Follow-ups.** *Cost of gVisor or Kata?* Syscall-heavy and I/O-heavy work is slower, startup takes
longer, and some features are missing. *Why dedicated nodes?* Limits do not cover shared caches and
memory bandwidth.

**Weak answer:** "Containers are isolated, so just run it."

</details>

More entries: [interview bank, Linux](../interview-bank/linux.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Container | namespaces (view) + cgroups (limits) + root filesystem + security profile |
| Namespaces | mnt, uts, ipc, pid, net, user, cgroup, time; `/proc/<pid>/ns`, `nsenter`, `unshare`, `lsns` |
| Not isolated (measured) | kernel version, `/proc/meminfo`, `/proc/loadavg`, global sysctls, wall clock |
| cgroup v2 | one tree; `cgroup.procs`, `cgroup.subtree_control`; processes only in leaves (else `EBUSY`) |
| pids.max (measured) | 20: "Cannot fork", `pids.events max 1` |
| cpu.max (measured) | `20000 100000`: 0.61 s CPU in 3 s |
| memory.max vs high (measured) | max 64 MiB: OOM-killed (137); high 64 MiB, no swap: unfinished after 60 s, 973 reclaim attempts, sleeps up to 2 s, pressure 99%, no kill |
| v2 extras | `memory.high/low/min`, PSI, writeback accounting, delegation |
| Kubernetes | cgroup v2 required by default since 1.35; driver reported by the runtime over CRI; `podPidsLimit`; `hostUsers: false` (GA 1.36); `RuntimeClass` sandboxes |

```text
lsns    nsenter -t PID -n CMD    cat /proc/PID/cgroup    stat -fc %T /sys/fs/cgroup    systemd-cgls
```

## Self-check

<details markdown="1"><summary>1. Why was the handmade container's shell PID 1?</summary>

It was the first process in a new PID namespace (`unshare --pid --fork`), with a fresh `/proc` mounted
for that namespace.

</details>

<details markdown="1"><summary>2. Why was MemTotal the same inside and outside?</summary>

`/proc/meminfo` reports the kernel's global figures; there is no memory namespace.

</details>

<details markdown="1"><summary>3. Why did writing cgroup.subtree_control fail with EBUSY at first?</summary>

The cgroup still contained processes; v2 allows distributing controllers to children only from cgroups
whose processes have moved into leaves.

</details>

<details markdown="1"><summary>4. Why was the process under memory.high not killed, and why did it not finish?</summary>

`memory.high` forces reclaim and sleeps (up to 2 s per return to user space) but never OOM-kills;
with only anonymous memory and no swap there was nothing to reclaim, so it kept being throttled.

</details>

<details markdown="1"><summary>5. How do you reduce the risk of a container escape through a host-kernel bug?</summary>

Stop sharing the kernel directly: a sandboxed runtime (gVisor) or a VM per workload (Kata, Firecracker).
That greatly reduces the host-kernel attack surface; an escape then needs a bug in gVisor or the
hypervisor.

</details>

<details markdown="1"><summary>6. How do you run ss inside a pod's network namespace from the node?</summary>

Find a process of the pod and run `nsenter -t <pid> -n ss -tanp`.

</details>

## Sources

- `namespaces(7)`, `pid_namespaces(7)`, `user_namespaces(7)`, `time_namespaces(7)`, `unshare(1)`, `nsenter(1)`. <https://man7.org/linux/man-pages/man7/namespaces.7.html>
- Linux kernel documentation: Control Group v2 (no internal processes, controllers, memory, cpu, pids). <https://docs.kernel.org/admin-guide/cgroup-v2.html>
- Kubernetes documentation: About cgroup v2; user namespaces; RuntimeClass; process ID limits. <https://kubernetes.io/docs/concepts/architecture/cgroups/>
- gVisor and Kata Containers documentation (sandboxed runtimes). <https://gvisor.dev/docs/>
- busybox 1.37.0 image (root filesystem used in the lab). <https://hub.docker.com/_/busybox>
