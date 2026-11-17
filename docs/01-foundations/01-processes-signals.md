# A1 Processes, threads and signals

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-17
**Prerequisites:** a Linux shell. Containers ([A4](index.md)) and Kubernetes pod shutdown
([B6](../02-life-of-a-request/06-failures-and-timing.md#3-graceful-shutdown-and-the-endpoint-removal-race))
build on this chapter.

**Progress**

- [ ] I can explain fork, exec and wait, and what a zombie and an orphan are
- [ ] I can say why PID 1 in a container is special, and what `docker stop` really does
- [ ] I know which signals can be caught, and how exit codes encode them
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

Most "the pod takes 30 seconds to stop", "deploys drop requests", "the node has 30,000 defunct
processes" and "our app never sees SIGTERM" incidents come from a few rules about Linux processes that
containers make visible: what PID 1 must do, how signals are delivered, and who cleans up after a
process exits. Interviews ask about them because they separate people who run containers from people
who understand what is running.

## Mental model

A **process** is a running program with its own memory, open files and identity (PID). The kernel
really schedules **tasks**; a **thread** is a task that shares memory and most resources with others in
the same process (its thread group). New processes come from copying an existing one (`fork`), which
then may replace its program (`exec`). When a process ends, its exit status is kept until the parent
collects it (`wait`); until then it is a **zombie**. If the parent dies first, the child is adopted by
PID 1, which is then responsible for collecting it.

A **signal** is a small asynchronous notification (a number) the kernel delivers to a process. Each
signal has a default action (terminate, ignore, stop, continue, dump core); a process may install a
handler or ignore most signals, but never `SIGKILL` or `SIGSTOP`.

The lab runs in a Debian container (`linux.Dockerfile`: procps, strace, tini, Python, gcc). Part 1 runs
inside one container; part 2 starts containers with different PID 1 programs and measures them from the
host. Every output below is from the tested run.

## How it actually works

### fork, exec and wait

```text
  shell PID before exec: 8
  after exec:       8 sleep
```

`fork()` creates a copy of the calling process (copy-on-write, so memory is shared until written). The
child gets a new PID; both continue from the same point. `exec()` replaces the program in the *current*
process: same PID, same open files (unless marked close-on-exec), new code. A shell running a command
forks and execs; `exec cmd` in a script skips the fork, so the command *becomes* the shell's process.
That matters for containers, as we will see: `exec` in an entrypoint script makes your application the
process that receives signals.

`wait()` (or `waitpid()`) lets the parent collect a child's exit status. That is not optional
bookkeeping: it is what frees the child's last trace in the process table.

### Process states

```text
  sleep: S -> after SIGSTOP: T -> after SIGCONT: S
```

| State | Meaning |
|---|---|
| `R` | running or runnable (waiting for a CPU) |
| `S` | interruptible sleep: waiting for an event, wakes for signals |
| `D` | uninterruptible sleep: inside the kernel, usually waiting for I/O; signals stay pending until the wait ends (except "killable" waits, which SIGKILL can interrupt) |
| `T` | stopped by a job-control signal (SIGSTOP, SIGTSTP, SIGTTIN, SIGTTOU) |
| `t` | stopped by a debugger while tracing |
| `Z` | zombie: exited, waiting to be collected |
| `I` | idle kernel thread |

`D` deserves attention: processes stuck in `D` (often on a hung NFS mount or a failing disk) usually
cannot be killed until the I/O returns or fails (since Linux 2.6.25 some waits are "killable" and give
way to SIGKILL, but they still show as `D`), and they count towards the load average ([A2](02-cpu-scheduling.md)), so load can be high while the CPUs
are idle.

### Zombies: dead, but not yet collected

The lab's C program forks a child that exits at once with status 7, and the parent sleeps before
calling `waitpid()`:

```text
  parent 31, child 33:      33      31 Z    zombie
  after kill -9 on the zombie:      33 Z    zombie
  reaped 33 exit=7; child now: ''
```

The child is `Z`: it has exited and released its memory, but its process table entry (PID, exit status,
resource usage) stays until the parent calls `wait()`. `kill -9` did nothing, because there is nothing
left to kill. Only the parent's `wait()` removed it, and the parent received the exit status 7.

A few zombies are harmless. Thousands are a bug in the parent, and they hold PIDs: a node or container
that runs out of PIDs (`pids.max` in cgroups, `kernel.pid_max` on the host) cannot start new processes.
The fix is never to kill the zombie; it is to make the parent wait, or to kill the parent so the zombie
is adopted and reaped by PID 1.

### Orphans and PID 1

```text
  orphan 47: ppid now 1 (docker-init)
```

When a parent exits first, its children are re-parented to the nearest ancestor *in the same PID
namespace* that declared itself a "child subreaper" with `prctl(PR_SET_CHILD_SUBREAPER)`
(`systemd --user`, `tini -s`), or else to PID 1 of that namespace. A subreaper outside the container,
such as containerd's shim, never adopts orphans from inside it; inside a container, PID 1 always
inherits them, and is expected to `wait()` for them. On a host that is systemd. In
a container it is whatever the image runs first, and most applications were never written to reap
children they did not create. Part 2 of the lab measured the consequence: a Python program as PID 1
started 20 short shell commands that each left an orphaned `sleep` behind:

```text
  plain: PID 1 = python3, zombie 'sleep' orphans after 3 s: 20  (all zombies: 21)
  init: PID 1 = docker-init, zombie 'sleep' orphans after 3 s: 0  (all zombies: 1)
```

With Python as PID 1, all 20 orphans became permanent zombies. With `docker run --init`, Docker runs
`tini` as PID 1; tini reaped every orphan and ran Python as its child. (The one remaining zombie in both
cases was Python's own last child, which Python had not yet waited for.) Applications that spawn
helpers (shell scripts, headless browsers, git, `sh -c` calls) are the usual sources.

### Threads are tasks in a thread group

```text
  python PID 57: tasks in /proc/57/task: 5; ps -L lines: 5
  TGID of each task: 57 57 57 57 57
  thread creation: flags=CLONE_VM|CLONE_FS|CLONE_FILES|CLONE_SIGHAND|CLONE_THREAD|CLONE_SYSVSEM|CLONE_SETTLS|CLONE_PARENT_SETTID|CLONE_CHILD_CLEARTID
  fork():          flags=CLONE_CHILD_CLEARTID|CLONE_CHILD_SETTID|SIGCHLD
```

On Linux both threads and processes are created by `clone()`; the flags decide what is shared. A thread
shares memory (`CLONE_VM`), files, filesystem information and signal handlers, and joins the creator's
thread group (`CLONE_THREAD`): every task in the group reports the same TGID, which is what tools call
the PID. `fork()` shares none of that. Consequences you will meet: `top` and `ps` show the process, while
`top -H`, `ps -L` and `/proc/<pid>/task` show its threads; the "PID" limit in cgroups (`pids.max`) counts
threads too; and a signal sent to a process is delivered to one thread of the group that does not block
it.

### Signals, handlers and exit codes

```text
    got SIGTERM, cleaning up
  graceful: exited after SIGTERM, exit status 0
  default: exited after SIGTERM, exit status 143
  ignore: still alive after SIGTERM, killed with SIGKILL, exit status 137
    signal(SIGKILL, handler): OSError: [Errno 22] Invalid argument
```

- A process **with a handler** decides what SIGTERM means: here it cleaned up and exited with 0.
- With the **default action**, SIGTERM terminates the process, and the shell reports **128 + signal
  number**: 143 for SIGTERM (15), 137 for SIGKILL (9). Seeing 137 in Kubernetes or Docker means the
  process was killed with SIGKILL: by the OOM killer or by the end of a grace period.
- A process can **ignore** SIGTERM; then only SIGKILL stops it.
- **SIGKILL and SIGSTOP cannot be caught, blocked or ignored**: the kernel refused the handler
  (`EINVAL`).

Signals worth knowing: `SIGTERM` (15, polite stop; what `kill` sends, and what `docker stop` and
Kubernetes send first unless the image's `STOPSIGNAL` says otherwise), `SIGKILL` (9), `SIGINT` (2, Ctrl-C), `SIGHUP` (1, terminal closed; by convention "reload
configuration" for daemons), `SIGQUIT` (3, Ctrl-\, core dump; JVMs print thread dumps),
`SIGCHLD` (a child changed state), `SIGSTOP`/`SIGCONT` (19/18 on x86 Linux), `SIGUSR1`/`SIGUSR2`
(application-defined), `SIGPIPE` (wrote to a closed pipe or socket), `SIGSEGV` (invalid memory access).

### PID 1 and `docker stop`

`docker stop` sends the container's stop signal (SIGTERM unless the image sets `STOPSIGNAL`) to PID 1,
waits for the timeout, then sends SIGKILL. Measured with `docker stop -t 10`:

```text
  sleep as PID 1 (no handler)                  PID 1 = sleep    stop took  10.4 s, exit code 137
  sleep under --init (tini forwards)           PID 1 = docker-init stop took   0.5 s, exit code 143
  shell form: sh -c 'sleep infinity; :'        PID 1 = sh       stop took  10.5 s, exit code 137
  python with a SIGTERM handler as PID 1       PID 1 = python3  stop took   0.5 s, exit code 0
```

`sleep` normally dies from SIGTERM in milliseconds. As PID 1 it ignored it for the full 10 seconds and
was SIGKILLed (137). The kernel protects the init process of a PID namespace: a signal sent to it by a
process in the same namespace or an ancestor namespace is discarded if PID 1 has left that signal at its
default action, that is, unless PID 1 has installed a handler. SIGKILL and SIGSTOP sent from an ancestor
namespace are forced through, which is how Docker can still kill it. (Signals the kernel raises for a
fault, such as SIGSEGV, still kill it.)

The fixes, all measured above:

1. **Handle SIGTERM in the application** (python with a handler: 0.5 s, exit 0). Best, because it lets
   the application drain and finish in-flight work.
2. **Run an init as PID 1**: `docker run --init`, `tini` or `dumb-init` in the image's `ENTRYPOINT`. It
   forwards signals to the application and reaps zombies (exit 143: the application died of the
   forwarded SIGTERM).
3. **Do not hide the application behind a shell**: the *shell form* of `CMD`/`ENTRYPOINT`
   (`CMD node server.js`) runs `/bin/sh -c "..."`. bash, BusyBox and upstream dash exec the last simple
   command, so a single command often ends up as PID 1 anyway; but whenever the shell cannot exec it
   (several commands, `&&`, a pipe, a trap, or a shell built without that optimisation) the shell stays
   PID 1 and does not forward signals. The lab forced that case with `sh -c 'sleep infinity; :'`, which
   waited the full timeout. Use the *exec form* (`CMD ["node", "server.js"]`) so it never depends on the
   shell, and end entrypoint scripts with `exec "$@"`.

On this Docker version (29.9.3, Docker Desktop) a plain `docker stop` without `-t` killed after about
3.5 s, not the 10 s the documentation describes; the lab records it without relying on it (open
question V-026; Docker 29.7 added a `default-stop-timeout` daemon option, which is the first thing to
check). Per container, `--stop-timeout` and `--stop-signal` override the defaults.

Two more kernel rules complete the picture. When a namespace's PID 1 exits, the kernel kills every other
process in that namespace, so the container ends when its init ends. And an *ignored* signal stays
ignored across `fork` and `exec`: a program started by a parent that set SIGTERM to "ignore" (or by
`nohup` for SIGHUP) never sees it, which `SigIgn` in `/proc/<pid>/status` reveals. Kubernetes uses its own value, `terminationGracePeriodSeconds`, 30 s by default,
counted from the start of the pod's termination and shared with any `preStop` hook.

### Process groups, sessions and who receives a signal

Processes belong to a **process group** (a pipeline in a shell is one group) and a **session** (one
login or terminal). Ctrl-C sends SIGINT to the whole foreground process group; `kill -TERM -<pgid>`
(negative number) signals a group. That is why killing a shell script's PID often leaves its children
running: they were never signalled. Supervisors can signal all of them: tini with `-g` signals the
process group, and systemd's default `KillMode=control-group` signals every process in the service's
cgroup.

## Hands-on

```bash
bash labs/01-linux-internals/run-a1.sh      # builds handbook-linux-lab:1 once; about 2 minutes
```

Commands to know:

```bash
ps -eo pid,ppid,pgid,stat,comm --forest          # tree with states and process groups
ps -eo stat | grep -c '^Z'                        # count zombies
ps -o ppid= -p <zombie>                           # who should be reaping it
cat /proc/<pid>/status | grep -E 'State|Tgid|PPid|Threads|SigCgt|SigIgn'   # handlers (SigCgt) and ignored signals
ls /proc/<pid>/task                               # threads
kill -TERM <pid>; kill -TERM -<pgid>              # one process; a whole group
strace -f -e trace=clone,clone3,execve,wait4 -p <pid>   # watch process creation and reaping
docker inspect -f '{{.Config.Cmd}} {{.Config.Entrypoint}}' <image>   # shell form or exec form?
```

`SigCgt` is a hex bit mask of signals the process has handlers for (signal N is bit N − 1); value
`0x4000` set means a SIGTERM handler. For PID 1 that answers "will SIGTERM be delivered at all?", not
whether the application drains properly: the JVM and the Go runtime install handlers either way.

Break-it exercises (predict first; details on the [lab page](../labs/linux-internals.md)):

1. Run `docker run --rm -it handbook-linux-lab:1 bash`, then `docker stop` it from another terminal. Does
   bash as PID 1 behave like sleep?
2. Write an entrypoint script that starts the application without `exec`. Measure `docker stop`, then
   add `exec`.
3. Start a container with `--pids-limit 50` and a fork loop. What error does the next command get?
4. Check `SigCgt` for PID 1 in each part-2 container. Which ones handle SIGTERM?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Container always takes the full grace period to stop, exit 137 | PID 1 has no SIGTERM handler, or a shell does not forward it | `SigCgt` of PID 1; `docker inspect` shows shell-form `CMD` | Exec form, `exec` in scripts, `--init`/tini, or a handler |
| Requests fail during deploys | Application exits on SIGTERM without draining | Errors line up with pod terminations | Handle SIGTERM: stop accepting, finish in flight, then exit (with a `preStop` delay, [B6](../02-life-of-a-request/06-failures-and-timing.md#3-graceful-shutdown-and-the-endpoint-removal-race)) |
| Thousands of `<defunct>` processes | Parent never calls `wait()`; or PID 1 does not reap orphans | `ps -eo ppid,stat` shows who the parent is | Fix the parent; tini as PID 1; restart the parent to hand zombies to PID 1 |
| "fork: Resource temporarily unavailable" | PID limit reached (`pids.max`, `ulimit -u`, `pid_max`), often zombies or thread leaks | `cat /sys/fs/cgroup/pids.current` vs `pids.max` | Reap zombies, fix thread leaks, raise the limit |
| Process cannot be killed | In `D` state (stuck in the kernel), or it is a zombie | `ps -o stat,wchan` | Fix the underlying I/O (storage, NFS); for zombies, the parent |
| Exit code 137 | SIGKILL: grace period ended, or OOM killer | `kubectl describe pod` shows `OOMKilled` or not | Handle SIGTERM faster, or fix memory ([A3](03-memory.md)) |
| Exit code 143 | Died of SIGTERM's default action | Normal for apps without handlers | Add a handler if draining matters |
| Children keep running after you kill a script | Only the script's PID was signalled | Children re-parented to PID 1 | Signal the process group; `exec` the final command |

## Trade-offs and alternatives

- **Init in the container or not.** tini or `--init` costs nothing and fixes signals and zombies for
  programs you do not control; a well-written single-process application with a SIGTERM handler that
  never spawns children does not need one. Default: add tini (or `--init`) to images that run scripts,
  shells or anything that forks.
- **Graceful or immediate shutdown.** Draining makes deploys clean but makes stops slower; set the
  grace period to the longest request plus the drain delay, not "as long as possible".
- **Threads or processes.** Threads share memory cheaply and need locks; processes isolate failures and
  scale across cores in runtimes that cannot run code in parallel threads (CPython's global interpreter
  lock, though a free-threaded build is supported since 3.14; Node.js's single event loop). Containers usually
  favour one main process per container, with threads inside.

## Production concerns

- **Every image**: exec-form `CMD`, `exec` in entrypoint scripts, an init where anything forks.
- **Every service**: a tested SIGTERM handler, a shutdown deadline shorter than the grace period, and a
  readiness change before shutdown.
- **Limits**: set `pids.max` (Kubernetes `podPidsLimit`) to contain fork bombs and leaks, and alert on
  zombie counts and PID usage on nodes.
- **Exit codes in alerts**: 137 and `OOMKilled` are different incidents; record both.

## Common misconceptions

- **"kill -9 removes a zombie."** It is already dead; only `wait()` by its parent removes it.
- **"SIGTERM always stops a process."** Not PID 1 without a handler, and not a process that ignores it.
- **"`docker stop` kills immediately."** It asks with SIGTERM and kills after the timeout.
- **"Threads are lightweight processes that do not count."** They are tasks: they count against PID
  limits and appear in `/proc/<pid>/task`.
- **"Exit 137 means out of memory."** It means SIGKILL; OOM is one cause, a grace-period timeout another.
- **"The shell passes signals to the command it runs."** Not when it is PID 1 waiting for a child, and
  not to a whole pipeline unless you signal the group.

## Interview section

### Say it out loud (about 60 seconds)

> Processes are created by fork, which copies the caller, and exec, which replaces the program in the
> same PID. When a process exits it stays a zombie until its parent calls wait; kill -9 cannot remove
> it. Orphans are adopted by PID 1, which must reap them. In a container, PID 1 is your application,
> and the kernel discards signals it has no handler for, so without a SIGTERM handler it ignores
> docker stop: in a lab, sleep as PID 1 took the full 10-second timeout and died of SIGKILL with exit
> code 137, while under tini it stopped in half a second. A shell-form CMD makes a shell PID 1 with the
> same problem. Fixes: exec form, exec in entrypoint scripts, an init like tini, and a real SIGTERM
> handler that drains. Exit codes are 128 plus the signal: 143 for SIGTERM, 137 for SIGKILL.

### Fundamental

**Q1. What is a zombie process, and how do you get rid of one?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** process lifecycle.

**Strong answer.** A zombie is a process that has exited but whose parent has not yet collected its
exit status with `wait()`. It uses no CPU or memory, only a process-table entry and its PID. You cannot
kill it, because it is already dead: in a lab, `kill -9` on a zombie changed nothing, and only the
parent's `waitpid()` removed it, returning its exit status. So you fix the parent: make it reap its
children, or terminate it, after which the zombie is adopted by PID 1 and reaped there, if PID 1 reaps.
Many zombies matter because they consume PIDs, and hitting a PID limit stops new processes from starting.

**Follow-ups.** *How do you find the parent?* `ps -o ppid= -p <pid>`. *Why are containers prone to
this?* PID 1 is often an application that never reaps orphans.

**Weak answer:** "Kill it with kill -9."

</details>

**Q2. What do exit codes 137 and 143 mean?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** signals and shell conventions.

**Strong answer.** A process killed by a signal is reported as 128 plus the signal number. 143 is 128 +
15, SIGTERM: the process died from the default action of a polite stop. 137 is 128 + 9, SIGKILL: it was
killed forcibly, usually because it ignored SIGTERM until the grace period ran out, or by the OOM
killer. In Kubernetes, `kubectl describe pod` says `OOMKilled` in the second case. A process that handled
SIGTERM and exited cleanly usually reports 0.

**Follow-ups.** *Can a process catch SIGKILL?* No; installing a handler fails with EINVAL. *What is
130?* SIGINT, Ctrl-C.

**Weak answer:** "137 means out of memory."

</details>

### Senior

**Q3. Every deploy, pods take 30 seconds to terminate and exit with 137. Why, and how do you fix it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** PID 1 signal semantics and image hygiene.

**Strong answer.** 30 seconds is Kubernetes' default grace period, and 137 means SIGKILL at its end, so
the main process never acted on SIGTERM. The usual causes: the image uses the shell form of `CMD` and
the shell stays PID 1 (it cannot exec the command) without forwarding the signal; an entrypoint script
starts the application without `exec`; or the application itself is PID 1 with no SIGTERM handler, and
the kernel discards signals that a namespace's PID 1 has no handler for. I measured two of them: a bare `sleep` and an
`sh -c` wrapper that could not exec both waited the full timeout and exited 137, while the same `sleep` under tini stopped in
half a second. I would check `SigCgt` and `SigIgn` in `/proc/1/status` and the image's `CMD`, then use the exec form,
`exec "$@"` in scripts, tini where anything forks, and a handler that drains in-flight work.

**Follow-ups.** *Why not just lower the grace period?* That turns slow stops into dropped requests.
*Where does `preStop` fit?* It runs before SIGTERM and eats into the same grace period.

**Weak answer:** "Set terminationGracePeriodSeconds to 5."

</details>

**Q4. A node shows tens of thousands of defunct processes and pods fail with "fork: Resource
temporarily unavailable". Walk me through it.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** zombies, PID limits and attribution.

**Strong answer.** Defunct processes are zombies; they hold PIDs, and the failure is a PID limit: the
pod's `pids.max`, the node's `kernel.pid_max`, or a per-user limit. First find who owns them: `ps -eo
ppid,stat | awk '$2 ~ /^Z/' | sort | uniq -c` gives the parents. If the parent is a container's PID 1, it
is an application that spawns helpers and never reaps orphans; in a lab, a Python PID 1 accumulated 20
zombies from 20 short shell commands, and the same program under tini accumulated none. The immediate
relief is restarting that container (its zombies disappear with the PID namespace); the fix is an init
(tini, `--init`, or `shareProcessNamespace` so the pause container is PID 1) or reaping in the
application, plus a `podPidsLimit` so one pod cannot exhaust the node.

**Follow-ups.** *Can threads cause the same error?* Yes, threads count against `pids.max`. *Why does
restarting the parent help?* Its zombies are re-parented to PID 1 and reaped.

**Weak answer:** "Reboot the node."

</details>

### Staff

**Q5. Write the shutdown contract for services on your platform.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** turning process semantics into a platform standard.

**Strong answer.** Images: exec-form entrypoints, `exec` at the end of scripts, tini or equivalent as
PID 1 when anything forks, and a non-root user. Applications: on SIGTERM, fail readiness, keep serving
in-flight and already-routed requests for a short drain, stop accepting new work, finish or cancel
outstanding work within a deadline, flush telemetry, then exit 0; never ignore SIGTERM. Platform:
a `preStop` delay to cover endpoint propagation, a grace period of drain plus the longest request plus
margin, PID limits per pod, and alerts on exit codes 137 without OOM (slow shutdowns) and on zombie
counts. Verification: a deploy-under-load test in CI that fails if any request errors during a rollout,
and a lint check on Dockerfiles for shell-form `CMD`.

**Follow-ups.** *Long-running jobs?* Checkpoint and resume, or a longer grace period for that workload
only. *Sidecars?* Native sidecar containers stop after the main container.

**Weak answer:** "Developers should handle SIGTERM."

</details>

More entries: [interview bank, Linux](../interview-bank/linux.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| exec | same PID, new program (`exec sleep` kept PID 8) |
| Zombie | `Z`; ignores `kill -9`; removed only by the parent's `wait()` |
| Orphans | adopted by PID 1 (or a subreaper in the same PID namespace); PID 1 must reap |
| Threads | `clone(CLONE_VM\|CLONE_THREAD\|…)`; same TGID; count in `pids.max` |
| Exit codes | 128 + signal: 143 SIGTERM, 137 SIGKILL, 130 SIGINT |
| Uncatchable | SIGKILL, SIGSTOP (handler: EINVAL) |
| PID 1 | signals without a handler are discarded: sleep as PID 1 ignored SIGTERM, killed after 10.4 s (137) |
| Fixes measured | `--init`/tini 0.5 s (143); handler 0.5 s (0); `sh -c` wrapper 10.5 s (137) |
| Zombies measured | python PID 1: 20 orphans became zombies; tini: 0 |
| Grace periods | `docker stop -t`; Kubernetes 30 s default, shared with `preStop` |

```text
ps -eo pid,ppid,stat,comm --forest    grep SigCgt /proc/1/status    kill -TERM -PGID    docker run --init
```

## Self-check

<details markdown="1"><summary>1. Why did kill -9 not remove the zombie?</summary>

It had already exited; a zombie is only an exit status waiting for the parent's `wait()`.

</details>

<details markdown="1"><summary>2. Why did sleep ignore SIGTERM as PID 1 but not as a normal process?</summary>

Signals sent to a PID namespace's init from its own or an ancestor namespace are discarded unless it
has a handler for them; only SIGKILL and SIGSTOP from an ancestor namespace are forced through.

</details>

<details markdown="1"><summary>3. Why did the `sh -c 'sleep infinity; :'` container also wait 10 s?</summary>

The shell was PID 1 (it could not exec sleep because another command followed), had no SIGTERM
handler, and did not forward the signal to sleep.

</details>

<details markdown="1"><summary>4. What distinguishes a thread from a process in clone()?</summary>

Threads share memory and join the thread group (`CLONE_VM`, `CLONE_THREAD` and others); fork shares
none of them.

</details>

<details markdown="1"><summary>5. Why did 20 zombies appear with Python as PID 1 and none with tini?</summary>

The orphaned `sleep` processes were adopted by PID 1; Python never called `wait()` for children it
did not create, while tini reaps everything.

</details>

<details markdown="1"><summary>6. A container exits with 137 but is not OOMKilled. What happened?</summary>

It was SIGKILLed at the end of the stop grace period, because it did not exit after SIGTERM.

</details>

## Sources

- `fork(2)`, `execve(2)`, `wait(2)`, `clone(2)`, `signal(7)`, `proc(5)`, `prctl(2)` (PR_SET_CHILD_SUBREAPER). <https://man7.org/linux/man-pages/>
- `pid_namespaces(7)`: signals and the namespace init process. <https://man7.org/linux/man-pages/man7/pid_namespaces.7.html>
- Docker documentation: `docker container stop`, `--init`, Dockerfile `CMD`/`ENTRYPOINT` shell and exec forms, `STOPSIGNAL`. <https://docs.docker.com/reference/dockerfile/>
- tini. <https://github.com/krallin/tini>
- Kubernetes documentation: pod termination and `terminationGracePeriodSeconds`. <https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle/#pod-termination>
- Kubernetes: process ID limits. <https://kubernetes.io/docs/concepts/policy/pid-limiting/>
