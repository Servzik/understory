# Lab: Linux internals

**Status: tested.** Part A1 (`run-a1.sh`, 8 checks) part A2 (`run-a2.sh`, 5 checks) part A3 (`run-a3.sh`, 7 checks) part A4 (`run-a4.sh`, 7 checks) part A5 (`run-a5.sh`, 4 checks) part A6 (`run-a6.sh`, 6 checks) part A7 (`run-a7.sh`, 7 checks), part A8 (`run-a8.sh`, 8 checks) and part A9 (`run-a9.sh`, 7 checks) ran end to end on 2026-11-17 and 2026-11-18 with every check
passing (Docker Desktop 29.9.3, WSL2 kernel 6.18; a locally built Debian 13 image with procps-ng 4.0.4,
strace 6.13, tini 0.19.0, libcap2-bin (`capsh`), iproute2, Python 3.13.5 and gcc 14.2).
**Time:** about 2 minutes to run, 30 minutes to read and try the break-it exercises.
**Teaches:** A1 to A9.

## Prerequisites

Docker. Nothing runs on your host except `docker` commands; the image is built once from
`linux.Dockerfile`.

## Part A1: processes, threads and signals

```bash
bash labs/01-linux-internals/run-a1.sh
```

Part 1 runs `a1-processes.sh` inside one container (with `--init`, so tini is PID 1 and adopts orphans).
Part 2 starts containers with different PID 1 programs and measures them from the host. Results from the
tested run:

| Section | Measured |
|---|---|
| 1. exec | `exec sleep` kept PID 8 |
| 2. States | `S` → `T` after SIGSTOP → `S` after SIGCONT |
| 3. Zombie | child `Z`; `kill -9` changed nothing; the parent's `waitpid()` reaped it with exit status 7 |
| 4. Orphan | re-parented to PID 1 (`docker-init`) |
| 5. Threads | 5 tasks with one TGID; thread `clone()` flags include `CLONE_VM` and `CLONE_THREAD`, `fork()` only `SIGCHLD` and child TID flags |
| 6. Signals | handler: exit 0; default: 143; ignored SIGTERM then SIGKILL: 137; `signal(SIGKILL, ...)`: `EINVAL` |
| 7. `docker stop -t 10` | `sleep` as PID 1: 10.4 s, 137; with `--init`: 0.5 s, 143; `sh -c` wrapper: 10.5 s, 137; Python with a handler: 0.5 s, 0 |
| 8. Zombie reaping | Python as PID 1: 20 orphaned `sleep` zombies after 3 s; with `--init`: 0 |

First-run lessons kept in the script: on this Docker version a plain `docker stop` (no `-t`) killed
after about 3.5 s rather than 10 s (V-026), so the script passes `-t 10` explicitly and records the
default separately; and the zombie count must look only at the orphaned `sleep` processes, because
Python's own last child is also briefly a zombie in both cases.

Break it further (predict first): `docker stop` an interactive `bash` container; an entrypoint script
with and without `exec`; a fork loop under `--pids-limit 50`; read `SigCgt` for PID 1 in each part-2
container.

## Part A2: CPU scheduling, limits and load

```bash
bash labs/01-linux-internals/run-a2.sh
```

The script starts containers with different CPU settings (`--cpus`, `--cpu-shares`, `--cpuset-cpus`) and
runs `cpu_tools.py` inside them. On the tested Docker Desktop VM containers saw 32 CPUs. Results:

| Section | Measured |
|---|---|
| 1. Quota | 5 ms task with 3 spinning processes: `--cpus 4` p50 5.0, p99 5.0 ms, never throttled; `--cpus 1` p50 49.7, p99 62.1 ms, throttled 59 of 59 periods, `throttled_usec` 14.5 s, `cpu.pressure` `total` +3.5 s (its `avg10` of 25 lags in a 6 s run) |
| 2. Weights | `--cpu-shares` 1024 and 512 became `cpu.weight` 100 and 59; one shared CPU split 1.68:1 (weights 1.69:1) |
| 3. nice | nice 0: 90%, nice 10: 10% of one CPU |
| 4. Context switches | sleeper: 3,332 voluntary, 0 involuntary; spinners: 0 voluntary, about 1,700 involuntary |
| 5. Load average | 8 spinners for 30 s raised the 1-minute load by about 1.9; two containers read identical values |

First-run lessons kept in the script: the two weight containers must start spinning at the same moment
(started one after the other, the first ran alone for a while and the split looked wrong); and the load
check compares containers with each other rather than expecting a fixed rise, because earlier sections
leave the load elevated.

Break it further: `--cpus 2`, and a 10 ms quota period; zero burners at `--cpus 1`; the weight test on
two different CPUs; eight `vfork()` parents in `D` state and the load average.

## Part A3: virtual memory, page cache and the OOM killer

```bash
bash labs/01-linux-internals/run-a3.sh
```

Containers with memory limits run `mem_tools.py`; test files are written with `dd` to a tmpfs or a
throwaway Docker volume (removed by the script). Results:

| Section | Measured |
|---|---|
| 1. Overcommit | 1 GiB private anonymous mapping: RSS 9 MB; touched: RSS 1 GiB, one minor fault per 4 KiB page (THP `madvise`) |
| 2. Faults | tmpfs (eviction does not apply): no major faults. Disk-backed volume, first read after eviction: 1 major fault but 15.3 ms (readahead); second read: 0 major, 1.0 ms |
| 3. RSS vs PSS | two processes reading one 100 MiB file: RSS about 110 MB each, PSS about 55 MB |
| 4. Page cache under a limit | 512 MiB read under `memory.max` 128 MiB: cache 114 MiB, 702 `max` events, about 130,000 pages scanned and reclaimed, no OOM |
| 5. OOM | 512 MiB of anonymous memory under 128 MiB: exit 137, `OOMKilled=true` |
| 6. Victim | 300 MiB limit, 140 + 100 MiB held, 110 MiB more requested: the 140 MiB process died; with `oom_score_adj` 1000 on the 100 MiB one, it died instead |
| 7. `free` | 15,841 MiB total (the VM) in a container limited to 128 MiB |

First-run lessons kept in the script: a file just written has dirty pages that `POSIX_FADV_DONTNEED`
cannot drop, so it is `fsync`ed first; a tmpfs file never produces major faults, so the disk-backed case
uses a volume; Python's `mmap.mmap(-1, n)` is a *shared* mapping by default, so the overcommit test
passes `MAP_PRIVATE`; and the victim test needs sizes where one kill frees enough, or the killer takes a second
process too.

Break it further: tmpfs writes over the limit; the OOM test with swap allowed; `oom_score_adj` −1000 on
the largest process; strict overcommit on a VM.

## Part A4: a container by hand

```bash
bash labs/01-linux-internals/run-a4.sh
```

The script exports the files of `busybox:1.37.0` from Docker, then runs `a4-container.sh` in a privileged
container (`--cgroupns=private`) that creates namespaces with `unshare` and cgroups by writing to
`/sys/fs/cgroup`. Results:

| Section | Measured |
|---|---|
| 1. Handmade container | hostname `handmade`, the shell is PID 1, only `lo`, busybox's files as `/`; the outer hostname unchanged |
| 2. `/proc/<pid>/ns` | an unshared process had new `uts` and `net` IDs and the same `mnt` and `pid` IDs |
| 3. Not isolated | kernel version, `/proc/loadavg`, `vm.swappiness`, `MemTotal` and the clock identical inside and out |
| 4. No internal processes | enabling controllers with processes in the cgroup: `Device or resource busy`; after moving them to a leaf: `cpu memory pids` |
| 5. `pids.max` 20 | `Cannot fork`; `pids.events max 1` |
| 6. `memory.max` vs `memory.high` (64 MiB, no swap, 80 MiB allocated) | max: OOM-killed, 137, `oom_kill 1`; high: unfinished after 60 s (stopped by `timeout`), `high 973` (reclaim attempts), `oom_kill 0`, memory pressure `some avg10` 98.7 (0.02 s with no limit) |
| 7. `cpu.max` `20000 100000` | 0.61 s of CPU in 3 s |

First-run lessons kept in the script: the first version allocated 120 MiB under `memory.high` and the
whole run hung, because with no swap and nothing reclaimable a throttled task makes almost no progress;
the test now allocates 80 MiB under `timeout 60` and reports the stall.

Break it further: `unshare --pid` without `--fork`; the container without `--net`; `memory.high` with
swap allowed; an unprivileged user namespace.

## Part A5: capabilities, no_new_privs and seccomp

```bash
bash labs/01-linux-internals/run-a5.sh
```

Ordinary containers with different security options. Docker Desktop's WSL2 kernel has no AppArmor or
SELinux (`docker info` lists `seccomp` and `cgroupns` only), so LSMs are not measured. Results:

| Section | Measured |
|---|---|
| 1. Capability sets | default root: 14 (`a80425fb`), 2 seccomp filters; `--cap-drop ALL`: 0; `--user 1000`: 0 effective, 14 bounding; `--privileged`: 41, 1 filter; `seccomp=unconfined`: 14, 1 filter (the remaining filter is inherited from Docker Desktop's environment) |
| 2. Missing capabilities | `ip link add`: `Operation not permitted` until `NET_ADMIN`; chown fails with `--cap-drop CHOWN`; mount `permission denied` until `SYS_ADMIN`; user 1000 binds port 80 because `ip_unprivileged_port_start` is 0 |
| 3. no_new_privs | setuid-root `id` run as user 1000: `euid=0(root)` by default; stays 1000 with `no-new-privileges` |
| 4. seccomp | default profile: `unshare --user` not permitted; unconfined: works; custom ERRNO profile: `mkdir` not permitted; custom KILL_PROCESS profile: `Bad system call`, exit 159 |

First-run lessons kept in the script: even `--privileged` showed seccomp mode 2 on Docker Desktop, so the
script reports the number of filters (2 by default, 1 with Docker's filter removed) rather than the mode.

Break it further: the setuid test with `--cap-drop ALL`; `SYS_ADMIN` plus unconfined seccomp; an
allowlist seccomp profile for `echo`; listing setuid binaries in the image.

## Part A6: systemd as a supervisor

```bash
bash labs/01-linux-internals/run-a6.sh
```

`systemd.Dockerfile` builds Debian with systemd 257 as PID 1 (units that cannot work in a container,
such as logind, getty and module loading, are masked). The script starts it privileged with a private
cgroup namespace and runs `a6-systemd.sh` inside. A container has no firmware, boot loader, kernel or
initramfs stage, so only userspace boot is measured. Results:

| Section | Measured |
|---|---|
| 1. Boot | `Startup finished in 198ms (userspace)`; slowest units journal flush and journald |
| 2. Service cgroup | `demo-web` ran in `/system.slice/demo-web.service`; after `kill -9` it stayed failed (`Result=signal`), no `Restart=` |
| 3. Ordering | `Requires=` without `After=`: app started 2.00 s before its dependency finished; with `After=`: 0.04 s after |
| 4. Start limit | `Restart=on-failure`, `StartLimitBurst=3`: 3 starts logged, then "Start request repeated too quickly"; `NRestarts=3`, unit failed |
| 5. `MemoryMax=32M`, `MemorySwapMax=0` | running unit's cgroup `memory.max` 33554432, `memory.swap.max` 0; 128 MiB allocation: `Result=oom-kill`, status 9 |
| 6. Stop | process ignoring SIGTERM, `TimeoutStopSec=3`: stopped after 3.0 s with SIGKILL, `Result=timeout` |
| 7. Journal | trusted fields `_SYSTEMD_UNIT`, `_SYSTEMD_CGROUP`, `_PID`, `_COMM` next to `MESSAGE` and `PRIORITY` |

First-run lessons kept in the script: the unordered app's `systemctl start` returns before its
dependency finishes, so the script waits before comparing timestamps; and this systemd reports the
start-limit case as `Result=exit-code`, so the check uses the journal message and the restart count.

Break it further: `Restart=always` and repeated kills; a longer `RestartSec=`; `Wants=` with a failing
dependency; `ExecStartPre=/bin/false`.

## Part A7: file systems and I/O

```bash
bash labs/01-linux-internals/run-a7.sh
```

`io.Dockerfile` adds e2fsprogs 1.47.2, fio 3.39 and sysstat 12.7.5. The script creates small ext4 file
systems in loop devices inside a privileged container, with the images on a throwaway Docker volume (the
VM's virtual disk, which the host can cache: absolute speeds are not representative). Loop devices are
set up with `--direct-io=on`. Results:

| Section | Measured |
|---|---|
| 1. Deleted but open | after `rm`: `du` 1 MiB, `df` 201 MiB; found in `/proc/<pid>/fd` as `(deleted)`; truncating it there: `df` 1 MiB |
| 2. Inodes | file system with 128 inodes: 116 files created, then `No space left on device` with 1% of space used and 100% of inodes |
| 3. Reserved blocks | 3,276 of 65,536 blocks reserved; user 1000 got ENOSPC at "100%" with 204K avail; root still wrote 2 MiB |
| 4. Links | hard link kept the data after `rm` (same inode 13); symlink dangled |
| 5. Write path | 200 MiB buffered in 0.06 s, `Dirty` 2 → 202 MiB, `sync` 0.10 s; 2,000 × 4 KiB: 0.003 s without fsync, 8.6 s with fsync after each (4.3 ms each) |
| 6. dd modes | buffered 1.8 GB/s, O_DIRECT 1.3 GB/s, `conv=fsync` 1.7 GB/s |
| 7. Queue depth | iodepth 1: 3,725 IOPS, 256 µs, `%util` 91; iodepth 32: 157,968 IOPS, 199 µs, `aqu-sz` 28.8, `%util` 100; IOPS × latency = 0.95 and 31.4 requests in flight |

First-run lessons kept in the script: `df -i` cannot be combined with `--output`, so the inode check
uses `df --output=ipcent`; a loop device without `--direct-io=on` reads and writes its backing file through
the page cache, so the first run's O_DIRECT and fio numbers (5.5 GB/s, 744,000 IOPS) measured memory one
layer down; and the holder process must be seen holding the file before it is deleted.

Break it further: one inode per MiB and a source tree; `fdatasync`; fio random writes with `--fsync=1`;
`SIGHUP` instead of truncation.

## Part A8: performance tools and eBPF

```bash
bash labs/01-linux-internals/run-a8.sh
```

`perf.Dockerfile` builds a Debian 13 image with bpftrace 0.23.2, perf 6.12, strace 6.13, sysstat and gcc.
The container runs privileged with `/sys/kernel/debug` mounted, so bpftrace can load programs and use the
kernel's BTF (`/sys/kernel/btf/vmlinux`). Results:

| Section | Measured |
|---|---|
| 1. First 60 seconds | `vmstat 1` and `mpstat -P ALL 1` on an idle VM |
| 2. Overhead | `dd bs=1 count=200000` (about 400,000 system calls): plain 0.035 s (median of 5), under `strace -f -o /dev/null` 20.7 s (591×), counting every system call with bpftrace 0.043 s (median of 5, within noise); 400,048 calls per run |
| 3. strace finds the cause | a program printing only "no configuration found": `openat` returned `ENOENT` for `/etc/myapp/config.yaml` and `/root/.myapp.yaml` |
| 4. `strace -c` | 20,000 `os.stat` calls: `newfstatat` 99.06% of system-call time, 20,062 calls, 19 errors |
| 5. `perf record -g` | `hot_hash` 99.84% of samples (built with `-g -fno-omit-frame-pointer`) |
| 6. `perf stat` | task-clock 629 ms, 1 context switch, 59 page faults; cycles and instructions `<not supported>` (no PMU in this VM) |
| 7. Latency histogram | `clock_nanosleep` of a program sleeping 3 and 10 ms: 27 in `[2K, 4K)` µs, 27 in `[8K, 16K)` µs |
| 8. Verifier | `while (1)` rejected (`Error loading BPF program`); a read through a NULL pointer in a kprobe failed safely, leaving `@x: 0` |

Break it further: `strace -c` for the overhead test; perf without frame pointers (compare `perf report -g caller`); a histogram of
`args.ret` from `sys_exit_read`; a bounded loop in bpftrace.

## Part A9: resource limits and sysctls

```bash
bash labs/01-linux-internals/run-a9.sh
```

`tuning.Dockerfile` builds a Debian 13 image with nftables, conntrack, iproute2 and Python. Sections 1 to
6 run in one privileged container; every sysctl they write is in the container's own network namespace.
Section 7 asks Docker which sysctls and limits a container may set. Results:

| Section | Measured |
|---|---|
| 1. Open files | `prlimit --nofile=64:256` as uid 1000: 61 files opened, then `[Errno 24] Too many open files`; soft raised to 256; raising the hard limit refused |
| 2. Backlog | `listen(8)` and no `accept()`: 9 of 14 clients connected, 5 timed out; `Recv-Q 9`, `Send-Q 8`; `TcpExtListenOverflows` 23 |
| 3. somaxconn | with `somaxconn=16`, `listen(4096)` got `Send-Q 16` |
| 4. Ports | 10-port range: 10 connections to 127.0.0.1, then `[Errno 99] Cannot assign requested address`; 10 more to 127.0.0.2 on the same ports |
| 5. TIME_WAIT | 10 ports all in `TIME_WAIT`: `tcp_tw_reuse=0` refused a new connection, `2` (default, loopback) reused one |
| 6. conntrack | `nf_conntrack_max` 262144 and read-only in the container; 200 UDP flows made 200 entries; 7 s later (UDP timeout 5 s) `conntrack -L` listed 0 while `conntrack -C` still said 200, then 0 after the listing |
| 7. Docker | default nofile 1048576/1048576; `--sysctl net.core.somaxconn=1024` and a port range accepted; `--sysctl fs.file-max` refused as not allowed; `--ulimit nofile=4096:8192` applied |

First-run lessons kept in the script: the TIME_WAIT test waits 4 s because its server closes connections
one at a time, and the conntrack check uses `conntrack -L` because the count includes expired entries
until they are collected.

Break it further: `prlimit --nofile=64:64`; `tcp_abort_on_overflow=1`; three destinations with the 10-port
range; `conntrack -C` once a second without listing.

## Teardown

Nothing to do: every container is started with `--rm` or removed by the script.

## What you should now be able to explain

- Why a zombie ignores `kill -9`, and what actually removes it.
- Why PID 1 in a container ignores SIGTERM without a handler, and three ways to fix it.
- Why 137 and 143 mean SIGKILL and SIGTERM.
- How threads and processes differ in `clone()`, and why threads count against PID limits.
- Why a CPU limit stalls a multi-threaded process inside each 100 ms period, how weights split a
  contended CPU, and why load average inside a container is the host's.
- Why reserving memory is not using it, why page cache does not cause OOM kills, and how the OOM
  killer picks its victim.
- What namespaces isolate and what they do not, the cgroup v2 no-internal-processes rule, and why
  `memory.high` without reclaimable memory stalls instead of killing.
- What root in a container may do, why `no_new_privs` stops setuid escalation, and what seccomp
  blocks.
- Why strace slows a process by orders of magnitude while an eBPF counter barely does, what perf needs
  to show stacks, and what the eBPF verifier refuses.
- Which limit produces "Too many open files", why an application's backlog is capped by `somaxconn`,
  why ephemeral ports run out per destination, and which sysctls a container or pod may set.
- How systemd orders, restarts, limits and stops services, and where it logs why they failed.
- Why `df` and `du` disagree, why ENOSPC can mean inodes or reserved blocks, what `fsync` costs, and
  why `%util` misleads on parallel devices.
