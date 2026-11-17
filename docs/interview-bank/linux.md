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
