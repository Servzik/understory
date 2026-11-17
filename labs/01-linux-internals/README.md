# Lab: Linux internals

**Status: tested.** Part A1 (`run-a1.sh`, 8 checks) part A2 (`run-a2.sh`, 5 checks) and part A3 (`run-a3.sh`, 7 checks) ran end to end on 2026-11-17 with every check
passing (Docker Desktop 29.9.3, WSL2 kernel 6.18; a locally built Debian 13 image with procps-ng 4.0.4,
strace 6.13, tini 0.19.0, Python 3.13.5 and gcc 14.2). Parts for A4 to A9 are added with those chapters.
**Time:** about 2 minutes to run, 30 minutes to read and try the break-it exercises.
**Teaches:** A1, A2, A3.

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
