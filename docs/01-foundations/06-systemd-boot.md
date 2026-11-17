# A6 systemd and the boot process

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-18
**Prerequisites:** [A1](01-processes-signals.md) (PID 1, signals), [A4](04-cgroups-namespaces.md) (cgroups).

**Progress**

- [ ] I can trace a machine from power-on to a login prompt and name what each stage does
- [ ] I can write a unit file and explain dependencies versus ordering
- [ ] I can explain how systemd restarts, limits and stops a service, and read why it failed
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

Every Linux server and Kubernetes node is run by systemd: it starts the kubelet and the container
runtime, restarts them when they crash, gives each its cgroup, and collects their logs. "The node is
NotReady because the kubelet keeps restarting", "boot takes four minutes", "my service starts before the
network is up", "it was restarted until systemd gave up": all are systemd questions. Interviews ask about
the boot sequence and unit semantics because they show whether you can operate a host rather than only
deploy to it.

## Mental model

Booting hands control along a chain, each stage loading the next:

1. **Firmware** (UEFI, or legacy BIOS) initialises hardware and starts a boot loader from the EFI system
   partition (or the disk's first sector).
2. **Boot loader** (GRUB, systemd-boot) loads the kernel and an initial RAM file system (initramfs),
   passing the kernel command line.
3. **Kernel** initialises CPUs, memory and drivers, unpacks the initramfs and runs its `/init`.
4. **initramfs** finds and mounts the real root file system (which may need drivers, RAID, LVM,
   encryption or network storage), then switches to it (`switch_root`). Many initramfs images (dracut,
   mkosi) run systemd themselves for this stage; Debian's initramfs-tools runs shell scripts.
5. **PID 1**, almost always systemd, brings the system up to its default target (for servers,
   `multi-user.target`) by starting units in dependency order, in parallel where possible.

systemd then stays as PID 1: a **supervisor** that starts, stops and restarts **units** (services,
sockets, mounts, timers, ...), puts each service in its own cgroup, and reaps orphans. Its configuration
is declarative unit files; its log is the journal.

The lab runs systemd 257 as PID 1 in a privileged Debian container (`systemd.Dockerfile`) and drives it
with `systemctl`; every output below is from the tested run. A container skips firmware, boot loader,
kernel and initramfs, so the first four stages are explained, not measured.

## How it actually works

### Units, targets and the boot

```text
  Startup finished in 198ms (userspace)
  49ms systemd-journal-flush.service
  38ms systemd-journald.service
  10ms systemd-tmpfiles-setup.service
```

A **unit** is anything systemd manages: `.service` (a process), `.socket`, `.mount`, `.timer`,
`.target` (a named group, like a runlevel), `.slice` (a cgroup subtree), and others. Booting means
"start `default.target`" and everything it pulls in. `systemd-analyze` reports how long each phase took
(on a real machine also kernel and initrd, and firmware and loader when the boot loader reports them, as
systemd-boot does); `systemd-analyze blame` lists units by how long they took to start, and
`systemd-analyze critical-chain` shows the chain that actually determined when boot finished,
which is what to look at for a slow boot (a unit that takes long but runs in parallel does not matter).

### A service is a supervised process in its own cgroup

The lab's first unit:

```ini
[Unit]
Description=Demo web server
[Service]
ExecStart=/usr/bin/python3 -m http.server 8080
```

```text
  MainPID 107; its cgroup: 0::/system.slice/demo-web.service
  ActiveState=active SubState=running
  after kill -9 of the main process: ActiveState=failed Result=signal (no Restart= set)
```

systemd started the process in its own cgroup, `/system.slice/demo-web.service`, so it can account for,
limit and kill everything the service starts, including children that double-fork away from their
parent (the old reason daemons escaped supervision). When the main process was killed, the unit became
`failed` with `Result=signal` and stayed down, because the unit did not ask to be restarted.

The `Type=` setting tells systemd when a service counts as started: `simple` (as soon as it is forked),
`exec` (after the program has been executed successfully; preferred over `simple`, because a failed exec
then counts as a failed start), `notify` (when the program says so through `sd_notify`; containerd's unit
uses it), `notify-reload` (notify, plus a reload protocol), `oneshot` (when the command finishes, for setup
tasks), `forking` (old daemons that fork into the background), `dbus` and `idle`. Getting it wrong makes
dependants start too early. (The kubelet sends a readiness notification, but its packaged unit is
`Type=simple`, so systemd ignores it.)

### Dependencies are not ordering

systemd separates *whether* units start together from *in which order*:

- **Requirement**: `Wants=` (start the other unit too, whatever happens to it), `Requires=` (start it;
  stop or restart this unit when the other is *explicitly* stopped or restarted, and do not start this one
  if the other fails, but only when `After=` is also set), `BindsTo=` (stronger: also stop when the other
  exits or fails on its own).
- **Ordering**: `After=` and `Before=` (wait for the other to finish starting; reversed when stopping).

Without ordering, required units start **in parallel**. A unit `app` that `Requires=` a slow oneshot
`slow-dep` (2 s), with and without `After=slow-dep.service`:

```text
  unordered app started -2.00 s relative to the dependency finishing
  ordered   app started +0.04 s relative to the dependency finishing
```

Without `After=` the app started two seconds before its "requirement" was ready. This is the most common
unit-file bug: `Requires=postgresql.service` alone does not wait for the database. Two related traps:
`network.target` only means the network management stack is up (its main job is ordering shutdown so
services stop before the network); services that need working connectivity should order after
`network-online.target` (and want it). And ordering only waits for "started", which
for `Type=simple` means forked, not ready.

### Restarts and start limits

```ini
[Unit]
StartLimitIntervalSec=20
StartLimitBurst=3
[Service]
ExecStart=/bin/sh -c 'echo starting; exit 1'
Restart=on-failure
RestartSec=200ms
```

```text
  ActiveState=failed Result=exit-code NRestarts=3
  journal: starting
  journal: crashy.service: Failed with result 'exit-code'.
  journal: crashy.service: Start request repeated too quickly.
  journal: crashy.service: Failed with result 'exit-code'.
  starts logged: 3
```

`Restart=on-failure` restarted the crashing service after 200 ms each time, until the **start limit**
(here 3 starts within 20 s) was reached; then systemd refused further starts ("Start request repeated too
quickly") and left the unit `failed`. The numbers fit together: three starts ran (the first and two
restarts), and the third restart was scheduled, counted in `NRestarts=3`, and refused. This systemd kept
`Result=exit-code` from the last real run rather than reporting `start-limit-hit`, so an alert that looks
only for `start-limit-hit` would miss this case; the journal message is the reliable sign. It stays failed until someone runs `systemctl reset-failed` or the
interval expires and something starts it again. This protects the machine from a hot crash loop. The
defaults are 5 starts in 10 s. Services that must keep trying are configured not to hit it: the packaged
kubelet unit uses `Restart=always`, `RestartSec=10` and `StartLimitInterval=0` (no limit), so a broken
kubelet shows as "activating (auto-restart)" every 10 s rather than giving up; containerd uses
`Restart=always` with `RestartSec=5`. For your own units, prefer a delay and back-off (`RestartSteps=`,
`RestartMaxDelaySec=`, systemd 254 and later) over removing the limit. `Restart=always` also restarts
after a clean exit.

### Resource limits are cgroup settings

```text
  unit MemoryMax=33554432; the running unit's cgroup memory.max: 33554432 memory.swap.max: 0
  Result=oom-kill ExecMainStatus=9
```

`MemoryMax=32M` in the unit became `memory.max` of the service's cgroup ([A4](04-cgroups-namespaces.md)),
read while the unit ran, and `MemorySwapMax=0` became `memory.swap.max` (on a host with swap, that is part
of why the process was killed rather than swapped). A process allocating 128 MiB was OOM-killed: systemd
reports `Result=oom-kill` and the SIGKILL status 9. `OOMPolicy=` decides what happens to the rest of the
unit when one of its processes is OOM-killed. The same pattern covers `CPUQuota=`, `CPUWeight=`, `TasksMax=`, `IOWeight=` and others. Slices group
services: everything here ran under `system.slice`; the kubelet puts pods under `kubepods.slice` when it
uses the systemd cgroup driver. `systemd-run --scope -p MemoryMax=...` applies the same limits to an
ad-hoc command.

### Stopping: SIGTERM, then SIGKILL

```text
  stop took 3.0 s; Result=timeout
  journal: stubborn.service: Killing process 244 (python3) with signal SIGKILL.
  journal: stubborn.service: Main process exited, code=killed, status=9/KILL
```

`systemctl stop` runs `ExecStop=` if it is set; then it sends SIGTERM (or `KillSignal=`) to whatever is
still running, waits `TimeoutStopSec=` (90 s by default, which also bounds `ExecStop=` itself), and then
sends SIGKILL. The lab's service ignored SIGTERM, so it died 3 s later with SIGKILL.
`KillMode=control-group` (the default) signals every process in the cgroup, so nothing is left behind.
Container runtimes are the deliberate exception: containerd's unit uses `KillMode=process` and
`Delegate=yes`, so restarting containerd does not kill the containers it started, and the subtree below
it is managed by the runtime rather than by systemd. This is the host-level
version of the container grace period in [A1](01-processes-signals.md).

### The journal

```text
  fields of one entry: ['MESSAGE', 'PRIORITY', '_COMM', '_PID', '_SYSTEMD_CGROUP', '_SYSTEMD_UNIT']
```

journald captures each service's stdout and stderr, kernel messages and syslog, and stores them as
structured entries. Fields starting with `_` are trusted, set by journald rather than the program: here
`_SYSTEMD_UNIT`, `_SYSTEMD_CGROUP`, `_PID` and `_COMM`. `MESSAGE` and `PRIORITY` come from the program or
its output stream. So `journalctl -u kubelet --since -1h -p warning` works
without the service knowing anything about logging. With the long-standing default `Storage=auto`, the journal is persistent only if `/var/log/journal`
exists (Debian, Ubuntu and Fedora create it; minimal images and containers often do not) and otherwise
lives in `/run/log/journal`, which a reboot erases. Even when persistent, messages are synced to disk
every `SyncIntervalSec=` (5 minutes) except critical ones, so the last minutes before a hard crash can be
missing.

### Changing units safely

- **Drop-ins**: `systemctl edit nginx` writes `/etc/systemd/system/nginx.service.d/override.conf`, which
  overrides only the settings you put in it, so package upgrades of the main unit still apply.
  `systemctl cat nginx` prints the unit and each drop-in in turn; `systemctl show nginx` gives the merged
  properties. Settings that take lists are added to, not replaced: to change `ExecStart=` a drop-in first
  needs an empty `ExecStart=` line.
- **`systemctl set-property`** changes resource limits of a running unit live (and persists them).
- **`systemctl mask`** links a unit to `/dev/null` so nothing can start it, stronger than `disable`.
- **`systemctl daemon-reload`** after editing unit files; a running service keeps its old settings until
  restarted.
- **Timers** replace cron for scheduled jobs (`OnCalendar=`, `Persistent=true` to catch up after
  downtime, `RandomizedDelaySec=` so a fleet does not run them at the same second), with the journal and
  cgroup limits for free.

### When boot goes wrong: generators, rescue and emergency

Lines in `/etc/fstab` are turned into `.mount` units by a generator at boot. A mount whose device does not
appear makes boot wait (by default 90 s: "A start job is running for dev-disk...") and then fail; for a
required file system systemd drops to `emergency.target`, a root shell with almost nothing started.
`nofail` makes a mount optional and `x-systemd.device-timeout=` shortens the wait. From the boot loader,
the kernel command line can choose where to stop: `systemd.unit=rescue.target` (single user with basic
services), `systemd.unit=emergency.target`, `rd.break` (a shell inside the initramfs, before the real root
is mounted), or `init=/bin/sh` as a last resort. Other supervisor features worth knowing: **socket
activation** (systemd holds the listening socket and starts the service on the first connection, so
restarts lose no connections), **`WatchdogSec=`** (the service must send `WATCHDOG=1` regularly or it is
restarted), and **`Condition*=`** (skip a unit quietly) versus **`Assert*=`** (fail it).

## Hands-on

```bash
bash labs/01-linux-internals/run-a6.sh      # about 1 minute; builds handbook-systemd-lab:1 once
```

Commands to know:

```bash
systemctl status <unit>; systemctl cat <unit>; systemctl show -p Result,NRestarts,MainPID <unit>
systemctl list-units --failed; systemctl reset-failed <unit>
journalctl -u <unit> -b -p warning --no-pager     # this boot, warnings and worse
journalctl -b -1 -e                               # the end of the previous boot (needs persistent storage)
systemd-analyze; systemd-analyze blame; systemd-analyze critical-chain
systemd-analyze verify /etc/systemd/system/<unit>.service
systemctl list-dependencies <unit>; systemd-cgls; systemd-cgtop
systemctl edit <unit>                              # drop-in override
```

Break-it exercises (predict first; details on the [lab page](../labs/linux-internals.md)):

1. Change `demo-web` to `Restart=always` and kill it repeatedly. How many kills until it stays down?
2. Give `crashy` `RestartSec=5`. Does it ever hit the start limit?
3. Make `app-ordered` use `Wants=` instead of `Requires=` and make `slow-dep` fail. Does the app start?
4. Add `ExecStartPre=/bin/false` to `demo-web`. What does `systemctl status` show?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Service failed, "Start request repeated too quickly" | Start limit after a crash loop | `journalctl -u`; `NRestarts` (`Result` may still say `exit-code`) | Fix the crash; `reset-failed`; longer `RestartSec=` |
| kubelet "activating (auto-restart)" every 10 s | Packaged unit restarts forever | `journalctl -u kubelet -b` | Fix the cause (config, certificates, runtime, swap, disk) |
| Service starts before its database or the network | Requirement without ordering; `network.target` instead of `network-online.target` | Logs show connection errors at boot | `After=` plus `Wants=`/`Requires=`; `network-online.target` |
| Dependants start before a service is ready | Wrong `Type=` (simple for a forking or slow-starting daemon) | Timestamps in the journal | `Type=notify` or `exec`; readiness in the program |
| Stop takes 90 s | Process ignores SIGTERM; default `TimeoutStopSec` | Journal "timed out", SIGKILL | Handle SIGTERM; set the timeout deliberately |
| Service killed with `oom-kill` | `MemoryMax=` reached | `Result=oom-kill`; kernel log | Raise the limit or fix memory use |
| Logs missing after a crash | Volatile journal, or the last minutes not yet synced | Only the current boot in `journalctl --list-boots` | `/var/log/journal` or `Storage=persistent`; shorter `SyncIntervalSec=` if needed |
| Slow boot | One unit on the critical path (network wait, fsck, a mount) | `systemd-analyze critical-chain` | Fix or reorder that unit; do not wait for network when not needed |
| Edits have no effect | No `daemon-reload`, or an override elsewhere | `systemctl cat` (all fragments), `systemctl show` (effective values) | `daemon-reload`, then restart |
| Boot stops in an emergency shell | Root or a `fstab` mount failed in the initramfs or early boot | Console messages, `journalctl -b` | Fix `fstab`/drivers; `nofail` and `x-systemd.device-timeout=` for optional mounts |

## Trade-offs and alternatives

- **systemd unit or container.** Host agents that must run before or outside Kubernetes (kubelet,
  container runtime, node exporters) are systemd units; applications are containers. Default: as little
  as possible directly on the host.
- **Restart forever or give up.** Start limits stop a hot loop from burning CPU and filling logs, but
  leave a service down until someone acts. Default: keep the limit for ordinary services and alert on
  failed units; for critical node agents restart forever with a delay and back-off, as the packaged
  kubelet and containerd units do, and alert on restart counts.
- **Timers or cron.** Timers integrate logging, limits and dependencies; cron is universal and familiar.
  Default: timers on systemd hosts.

## Production concerns

- **Alert on failed units** (`systemctl --failed`, node exporter's systemd collector).
- **Persistent journal with size limits** (`SystemMaxUse=`), shipped to central logging.
- **Drop-ins, not edited package units**, managed by configuration management.
- **Hardening options** for host services (`ProtectSystem=`, `NoNewPrivileges=`, `PrivateTmp=`,
  `CapabilityBoundingSet=`): the same kernel features as [A5](05-capabilities-seccomp-lsm.md),
  per service.

## Common misconceptions

- **"`Requires=` waits for the other service."** Only `After=` orders; measured: 2 s too early without it.
- **"`network.target` means the network works."** Use `network-online.target` for that.
- **"Restart=on-failure keeps a service up forever."** Until the start limit, unless the unit disables
  it; then it stays failed.
- **"`systemctl stop` kills the process."** It runs `ExecStop=`, sends SIGTERM to what is left, and kills
  after `TimeoutStopSec`.
- **"Killing the main process stops the service's children too."** systemd does, through the cgroup;
  a plain `kill` of one PID does not.
- **"journald loses nothing."** With volatile storage, logs before a reboot are gone; even persistent
  journals sync every 5 minutes.

## Interview section

### Say it out loud (about 60 seconds)

> Firmware starts a boot loader, the loader loads the kernel and an initramfs, the initramfs mounts the
> real root, and the kernel runs systemd as PID 1, which starts the default target's units in dependency
> order, in parallel where it can. Each service runs in its own cgroup, so systemd can limit and kill all
> its processes: in a lab, MemoryMax became memory.max and the service ended as oom-kill. Dependencies
> and ordering are separate: Requires without After started an app two seconds before its dependency was
> ready. Restart=on-failure restarts until the start limit, then systemd gives up with "start request
> repeated too quickly" and the unit stays failed; critical agents like the kubelet disable the limit and
> restart forever. Stop runs ExecStop, sends SIGTERM and SIGKILLs after TimeoutStopSec:
> a service ignoring SIGTERM died after the configured 3 seconds. The journal stores output with the unit,
> cgroup and PID as fields.

### Fundamental

**Q1. Walk me through what happens from power-on until the system is ready.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the boot chain.

**Strong answer.** The firmware (UEFI) initialises hardware and starts a boot loader from the EFI system
partition. The boot loader (GRUB or systemd-boot) loads the kernel and an initramfs and passes the kernel
command line. The kernel initialises hardware, unpacks the initramfs and runs its init, which loads the
drivers needed to find the root file system (RAID, LVM, encryption, network storage), mounts it and
switches to it. Then the kernel's PID 1, systemd, starts `default.target` and its dependencies, in
parallel where ordering allows. `systemd-analyze` splits the time between firmware, loader, kernel,
initrd and userspace, and `critical-chain` shows what really delayed boot.

**Follow-ups.** *Where would a typo in fstab stop boot?* In early userspace: the generated mount unit
waits for the device, fails, and systemd drops to an emergency shell unless the mount is `nofail`. *Secure Boot?* On mainstream distributions the
firmware verifies shim (signed by Microsoft), shim verifies GRUB and the kernel against the vendor's or
your enrolled keys; the classic initramfs is not signed, which unified kernel images address.

**Weak answer:** "BIOS loads Linux and then init scripts run."

</details>

**Q2. What is the difference between Requires= and After=?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** dependency versus ordering semantics.

**Strong answer.** `Requires=` (and `Wants=`) say which units start together; `After=`/`Before=` say
in which order. Without ordering, required units start in parallel. In a lab, an app that required a slow
dependency but had no `After=` started two seconds before the dependency was done; adding `After=` made it
wait. `Requires=` also stops this unit when the other is explicitly stopped, and prevents it starting when
the other fails (only with `After=`); `Wants=` does neither. And "after" only means after the other unit counts as started, which for `Type=simple` is
when it was forked, not when it is ready.

**Follow-ups.** *How do you wait for a working network?* `After=` and `Wants=network-online.target`.
*What is BindsTo?* Like Requires, but also stops this unit if the other goes away unexpectedly.

**Weak answer:** "They mean the same thing."

</details>

### Senior

**Q3. The kubelet on a node keeps failing and eventually stays down. How do you investigate?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** systemd supervision and debugging on a node.

**Strong answer.** `systemctl status kubelet` shows the state, the last result and recent log lines.
The packaged kubelet unit restarts forever every 10 seconds (`Restart=always`, start limit disabled), so
it usually shows "activating (auto-restart)"; if it is stopped for good, someone changed the unit or
masked it, or a custom unit hit its start limit ("Start request repeated too quickly", as in a lab where a
crashing unit was refused after three starts). `journalctl -u kubelet -b --no-pager` shows why it exited
each time: usually a bad flag or configuration, certificates, the container runtime not running
(check `containerd` too, and the ordering between them), cgroup driver or swap settings, or a full disk. I
fix the cause, then `systemctl reset-failed kubelet` and start it. `systemctl cat kubelet` shows drop-ins
that configuration management may have added, and `systemctl show -p NRestarts` how often it looped.

**Follow-ups.** *Why does the limit exist?* To stop a hot crash loop. *Why does the kubelet's unit
disable it?* A node without a kubelet is useless, so it must keep trying; the delay keeps the loop cheap.

**Weak answer:** "Reboot the node."

</details>

**Q4. A service takes 90 seconds to stop on every deploy. Why, and how do you fix it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the stop sequence.

**Strong answer.** `systemctl stop` sends SIGTERM to the service's processes and waits `TimeoutStopSec`,
90 seconds by default, before sending SIGKILL. Exactly 90 seconds means the process did not exit on
SIGTERM: it ignores or does not handle it, a wrapper script does not forward it, or it waits on something
during shutdown. In a lab, a service that ignored SIGTERM with `TimeoutStopSec=3` was killed after 3.0
seconds with `Result=timeout`. Fix the signal handling (or set `KillSignal=` to what the program expects),
use `ExecStop=` for programs with a proper shutdown command (SIGTERM still follows for anything left), and set `TimeoutStopSec` to a deliberate value
rather than the default.

**Follow-ups.** *Does systemd kill child processes?* Yes, the whole cgroup with the default
`KillMode=control-group`. *Where do you see it?* The journal shows the timeout and the SIGKILL.

**Weak answer:** "Use kill -9 in ExecStop."

</details>

### Staff

**Q5. How would you standardise host services across a fleet of Kubernetes nodes?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** operating the host layer at scale.

**Strong answer.** Keep the host minimal: an immutable or image-based node OS where possible, with the
kubelet, container runtime and a few agents as systemd units, everything else as DaemonSets. Configure
units with drop-ins from configuration management or the node image, never by hand. Every host unit has
correct ordering (runtime before kubelet, `network-online.target` where needed), `Type=notify` where the
daemon supports it (containerd), restart-forever with a delay for critical agents and back-off with start
limits for the rest, resource limits through slices so
system daemons cannot starve pods (and matching `system-reserved`), and hardening options. Persistent
journal with size limits, shipped centrally; alerts on failed units and restart counts. Boot time and
`critical-chain` tracked as part of node provisioning SLOs, since autoscaling depends on how fast nodes
become Ready.

**Follow-ups.** *Why slices?* So the kubelet's reservations match real cgroup limits. *What do you do with
a node whose units keep failing?* Cordon, drain and replace rather than repair by hand.

**Weak answer:** "SSH in and fix things when they break."

</details>

More entries: [interview bank, Linux](../interview-bank/linux.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Boot chain | firmware → boot loader → kernel + initramfs → mount root → systemd (PID 1) → `default.target` |
| Unit types | service, socket, device, mount, automount, swap, timer, target, slice, path, scope |
| Dependencies vs ordering | `Wants`/`Requires`/`BindsTo` vs `After`/`Before`; measured: no `After=` started 2 s early |
| `Type=` | simple, exec (preferred), notify, notify-reload, oneshot, forking, dbus, idle |
| Restarts | `Restart=on-failure`, `RestartSec=`; start limit default 5 in 10 s; measured: 3 starts, 3rd restart refused, `Result` stayed `exit-code`; kubelet unit disables the limit |
| Limits | `MemoryMax=` → cgroup `memory.max`; measured `Result=oom-kill` |
| Stop | `ExecStop=`, then SIGTERM to what is left, SIGKILL after `TimeoutStopSec` (90 s default); measured 3.0 s, `Result=timeout` |
| Journal | trusted fields `_SYSTEMD_UNIT`, `_SYSTEMD_CGROUP`, `_PID`, `_COMM`; persistent with `/var/log/journal` or `Storage=persistent`; synced every 5 min |
| Debug | `systemctl status`, `journalctl -u -b`, `systemd-analyze critical-chain`, `systemctl cat`, `reset-failed` |

## Self-check

<details markdown="1"><summary>1. Why did the unordered app start before its dependency finished?</summary>

`Requires=` only pulls the dependency in; without `After=` both start in parallel.

</details>

<details markdown="1"><summary>2. Why did demo-web stay down after kill -9?</summary>

No `Restart=` was set, so systemd recorded `Result=signal` and left it failed.

</details>

<details markdown="1"><summary>3. Why did crashy stop being restarted, with NRestarts=3 but only 3 starts?</summary>

It hit the start limit (3 starts in 20 s): the first start and two restarts ran, the third restart was
counted and refused, and the unit stayed failed until reset.

</details>

<details markdown="1"><summary>4. How did MemoryMax= stop the hungry service?</summary>

systemd wrote it to the unit cgroup's `memory.max`; the allocation reached it and the kernel OOM-killed
the process.

</details>

<details markdown="1"><summary>5. Why did stopping stubborn take exactly about 3 seconds?</summary>

It ignored SIGTERM; systemd sent SIGKILL when `TimeoutStopSec=3` expired.

</details>

<details markdown="1"><summary>6. Why might logs from before a crash be missing?</summary>

The journal was in volatile storage (`/run`), which does not survive a reboot, or the last messages had
not been synced yet (every 5 minutes by default).

</details>

## Sources

- `systemd.unit(5)`, `systemd.service(5)`, `systemd.kill(5)`, `systemd.resource-control(5)`, `systemd.special(7)`, `bootup(7)`. <https://www.freedesktop.org/software/systemd/man/latest/>
- `systemd-analyze(1)`, `journalctl(1)`, `journald.conf(5)`. <https://www.freedesktop.org/software/systemd/man/latest/systemd-analyze.html>
- systemd, "Running services after the network is up". <https://systemd.io/NETWORK_ONLINE/>
- kubelet systemd unit as packaged by the Kubernetes project. <https://github.com/kubernetes/release/blob/master/cmd/krel/templates/latest/kubelet/kubelet.service>
- containerd systemd unit. <https://github.com/containerd/containerd/blob/main/containerd.service>
- `systemd.journal-fields(7)`. <https://www.freedesktop.org/software/systemd/man/latest/systemd.journal-fields.html>
- Linux kernel documentation: early userspace and initramfs. <https://docs.kernel.org/filesystems/ramfs-rootfs-initramfs.html>
