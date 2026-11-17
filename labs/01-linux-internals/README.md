# Lab: Linux internals

**Status: tested.** Part A1 (`run-a1.sh`, 8 checks) ran end to end on 2026-11-17 with every check
passing (Docker Desktop 29.9.3, WSL2 kernel 6.18; a locally built Debian 13 image with procps-ng 4.0.4,
strace 6.13, tini 0.19.0, Python 3.13.5 and gcc 14.2). Parts for A2 to A9 are added with those chapters.
**Time:** about 2 minutes to run, 30 minutes to read and try the break-it exercises.
**Teaches:** A1.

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

## Teardown

Nothing to do: every container is started with `--rm` or removed by the script.

## What you should now be able to explain

- Why a zombie ignores `kill -9`, and what actually removes it.
- Why PID 1 in a container ignores SIGTERM without a handler, and three ways to fix it.
- Why 137 and 143 mean SIGKILL and SIGTERM.
- How threads and processes differ in `clone()`, and why threads count against PID limits.
