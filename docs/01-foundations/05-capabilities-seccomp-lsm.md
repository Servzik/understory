# A5 Capabilities, seccomp and LSMs

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-17
**Prerequisites:** [A4](04-cgroups-namespaces.md) (what a container is). Part F covers image and
admission security; this chapter is about what a running process is allowed to do.

**Progress**

- [ ] I can read a process's capability sets and say what it may do
- [ ] I can explain what no_new_privs, seccomp and an LSM each block, and why containers use all three
- [ ] I can write a Kubernetes securityContext that drops what a service does not need
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

Namespaces decide what a container *sees*; they do not decide what it may *do*. Root inside a default
container is still a privileged process on the host kernel, restricted by three separate mechanisms:
capabilities (which privileged operations it may perform), seccomp (which system calls it may make) and a
Linux Security Module such as AppArmor or SELinux (which objects it may touch). Many container escapes in
practice come from switching these off (`--privileged`, `CAP_SYS_ADMIN`, `seccomp=unconfined`, host
mounts); the rest exploit bugs in the runtime or the kernel, which these layers also make harder. Interviews ask how each works because platform teams set these defaults for everyone.

## Mental model

Root's power is not one thing. The kernel split it into about 40 **capabilities** (`CAP_NET_ADMIN` to
configure networking, `CAP_SYS_ADMIN` for a long list of administrative operations, `CAP_CHOWN`, ...),
and checks the relevant one before each privileged operation. A process holds them in several sets.
**seccomp** is a filter, written in classic BPF, that the kernel runs on every system call a process
makes, and that can refuse or kill. An **LSM** adds mandatory access control: a policy outside the process's control
that decides which files, sockets and capabilities it may use. **no_new_privs** is a one-way flag that
stops a process from gaining privileges through `exec`. A container runtime sets all of them before
starting your program.

The lab starts containers with different security options on Docker Desktop and observes the
result; every output below is from the tested run. Docker reports no AppArmor or SELinux support here
(`docker info` lists only `seccomp` and `cgroupns`), so LSMs are explained but not measured.

## How it actually works

### Capability sets

```text
  default         CapPrm=00000000a80425fb (14) CapEff=00000000a80425fb (14) CapBnd=00000000a80425fb (14) CapAmb=0000000000000000 (0) Seccomp=2 filters=2 NoNewPrivs=0
  --cap-drop ALL  CapPrm=0000000000000000 (0) CapEff=0000000000000000 (0) CapBnd=0000000000000000 (0) CapAmb=0000000000000000 (0) Seccomp=2 filters=2 NoNewPrivs=0
  --user 1000     CapPrm=0000000000000000 (0) CapEff=0000000000000000 (0) CapBnd=00000000a80425fb (14) CapAmb=0000000000000000 (0) Seccomp=2 filters=2 NoNewPrivs=0
  --privileged    CapPrm=000001ffffffffff (41) CapEff=000001ffffffffff (41) CapBnd=000001ffffffffff (41) CapAmb=0000000000000000 (0) Seccomp=2 filters=1 NoNewPrivs=0
  seccomp off     CapPrm=00000000a80425fb (14) CapEff=00000000a80425fb (14) CapBnd=00000000a80425fb (14) CapAmb=0000000000000000 (0) Seccomp=2 filters=1 NoNewPrivs=0
  default set: cap_chown,cap_dac_override,cap_fowner,cap_fsetid,cap_kill,cap_setgid,cap_setuid,cap_setpcap,cap_net_bind_service,cap_net_raw,cap_sys_chroot,cap_mknod,cap_audit_write,cap_setfcap
```

Each line comes from `/proc/self/status`; the hex masks decode with `capsh --decode`.

| Set | Meaning |
|---|---|
| Effective (`CapEff`) | what the kernel checks right now |
| Permitted (`CapPrm`) | what the process may make effective |
| Bounding (`CapBnd`) | the ceiling for permitted capabilities: nothing outside it can be gained through `exec` of a privileged file (the inheritable set is not limited by it, but Docker sets no inheritable capabilities) |
| Inheritable, Ambient | what may survive `exec`; ambient lets a non-root program keep capabilities across `exec` |

What the lab shows:

- **Root in a default Docker container holds 14 capabilities**, not 41. Docker drops the dangerous ones
  (`CAP_SYS_ADMIN`, `CAP_NET_ADMIN`, `CAP_SYS_MODULE`, `CAP_SYS_PTRACE`, ...) but keeps some that still
  matter, such as `CAP_NET_RAW` (raw sockets: ping, but also packet spoofing on the pod network) and
  `CAP_DAC_OVERRIDE` (ignore file permissions).
- **A non-root user has no effective capabilities** but the same bounding set. When a non-root process
  `exec`s an ordinary file it gets no capabilities; only a setuid-root file or a file with capabilities
  attached could raise it towards the bounding set, which is why `no_new_privs` matters (below).
- **`--cap-drop ALL` empties even the bounding set**, so nothing can be regained.
- **`--privileged` gives all 41**, and also removes Docker's seccomp filter, turns off AppArmor or
  SELinux confinement, gives access to all devices, unmasks the hidden parts of `/proc`, and makes `/sys`
  writable: it is no longer meaningfully contained.

(One seccomp filter remained in every container, even with `--privileged` or `seccomp=unconfined`; the
VM's PID 1 had none, so it is most likely inherited from Docker Desktop's own environment. Docker's own
default profile is the second filter.)

### What a missing capability looks like

```text
  create a network interface, default:        RTNETLINK answers: Operation not permitted
  create a network interface, +NET_ADMIN:      dummy0
  chown a file, default:                      owner now 1000
  chown a file, --cap-drop CHOWN:             chown: changing ownership of '/f': Operation not permitted
  mount a tmpfs, default:                     mount: /m: permission denied.
  mount a tmpfs, +SYS_ADMIN:                  mounted
  bind port 80 as user 1000, default:         bound
  ...and net.ipv4.ip_unprivileged_port_start: 0
```

A missing capability shows up as `EPERM` ("Operation not permitted"), indistinguishable at first sight
from a file permission problem, and from a seccomp denial. `strace` shows which system call failed.
The mount case is a good example: Docker's seccomp profile itself allows `mount`, `unshare` and `setns`
only when `CAP_SYS_ADMIN` is present, so adding the capability relaxed both layers at once and the lab
cannot say which one refused first. On hosts with AppArmor, Docker's `docker-default` profile also denies
mount, so `--cap-add SYS_ADMIN` alone still fails there. Three details:

- **`CAP_SYS_ADMIN` is "the new root".** It covers mount, many namespace operations, and a long list of
  administrative calls; with it, a container can mount host devices and escape. Adding it to fix one
  `EPERM` is almost never the right answer; find the specific capability or a different design.
- **Binding port 80 as a non-root user worked** without `CAP_NET_BIND_SERVICE`, because Docker (since
  20.10) sets the per-network-namespace sysctl `net.ipv4.ip_unprivileged_port_start` to 0 in containers
  that do not use the host network. In Kubernetes it depends on the runtime: containerd 2.0 and later
  enable unprivileged ports (and unprivileged ping through `net.ipv4.ping_group_range`) by default,
  containerd 1.7 did not. Low ports are not a reason to run as root.
- **File capabilities need the bounding set.** A binary marked with `setcap cap_net_bind_service+ep`
  fails to execute with EPERM when that capability is outside the bounding set, a common failure after
  "drop ALL" that is fixed by adding back that one capability.

### no_new_privs

```text
  default:                         uid=1000 gid=1000 euid=0(root) groups=1000
  --security-opt no-new-privileges: uid=1000 gid=1000 groups=1000
```

A copy of `id` with the setuid-root bit, run by user 1000: by default the setuid bit made its effective
UID 0, root, just as `sudo` or `passwd` work on a normal system. With `no_new_privs` set, `exec` cannot
grant anything (setuid and setgid bits and file capabilities are ignored), so it stayed user 1000. The
flag is inherited by all children and can never be cleared. It closes the most common path from a
compromised non-root process to root inside a container. Kubernetes sets it with
`allowPrivilegeEscalation: false`. (Unprivileged processes must also set it before installing their own
seccomp filter.)

### seccomp: filtering system calls

```text
  unshare --user (create a user namespace), default seccomp:    unshare: unshare failed: Operation not permitted
  unshare --user, --security-opt seccomp=unconfined:          uid=0(root) gid=0(root) groups=0(root)
  mkdir under a profile that denies mkdir (ERRNO):             mkdir: cannot create directory '/x': Operation not permitted
  uname under a profile that kills on uname (KILL_PROCESS):     Bad system call (core dumped)
  uname under a profile that kills on uname (KILL_PROCESS):     uname exit status 159
```

A seccomp filter sees each system call number and its arguments and returns an action: allow, return an
error (`SCMP_ACT_ERRNO`), kill the process (`SCMP_ACT_KILL_PROCESS`, signal SIGSYS, exit 128 + 31 = 159,
"Bad system call") or just the thread (`SCMP_ACT_KILL_THREAD`), trap, trace, log, or notify a user-space
supervisor. Docker's default profile is an allowlist that disables around 44 of the 300+ system calls,
ones rarely needed and often abused. Many are allowed back only with the matching capability: module
loading with `SYS_MODULE`, `reboot` with `SYS_BOOT`, `bpf` with `BPF` or `SYS_ADMIN`, `perf_event_open`
with `PERFMON` or `SYS_ADMIN`, and namespace and mount calls (`unshare`, `setns`, `mount`) with
`SYS_ADMIN`. Some stay blocked whatever you add, such as the kernel keyring calls. In the lab, creating a
user namespace failed under the default profile and worked with seccomp off. Custom profiles are JSON:

```json
{"defaultAction": "SCMP_ACT_ALLOW",
 "syscalls": [{"names": ["mkdir", "mkdirat"], "action": "SCMP_ACT_ERRNO"}]}
```

Why seccomp matters even with few capabilities: most kernel exploits need a specific, often obscure,
system call. Removing the system calls a workload never uses removes kernel attack surface. Kubernetes
pods get the runtime's default profile with `seccompProfile: {type: RuntimeDefault}`, and the kubelet can
make that the default for every pod (`seccompDefault`); without either, pods run *unconfined*.

### LSMs: AppArmor and SELinux (not measured here)

Linux Security Modules add mandatory access control: a policy the process cannot change, enforced on
top of permissions, capabilities and seccomp.

- **AppArmor** (Ubuntu, Debian; older SUSE releases): per-program profiles of allowed paths, capabilities and network
  use. Docker applies a `docker-default` profile where AppArmor is enabled; Kubernetes sets profiles with
  the `appArmorProfile` field in `securityContext`.
- **SELinux** (RHEL, Fedora, and new SUSE installs since 2025): every process and file has a label; policy decides which labels may
  access which. Containers run as `container_t` with a unique MCS category pair, so one container cannot
  read another's files even as root; volumes need relabelling (`:Z` in Docker and Podman) or the right
  context. "Permission denied" while file modes look correct is the classic sign; `ausearch -m avc` shows
  the denial.
- **Others**: Landlock lets unprivileged programs sandbox themselves; BPF LSM lets eBPF programs enforce
  policy (used by some security agents).

On this lab's machine Docker reported neither AppArmor nor SELinux, which is common on developer
machines and some cloud images. Check on the host or VM with `cat /sys/kernel/security/lsm` (inside a
container it is usually not mounted) and with `docker info`.

### Layers together, and user namespaces

The layers overlap on purpose. CVE-2022-0492, a container escape through the cgroup v1 `release_agent`
file, was blocked by any one of: the default seccomp profile, AppArmor or SELinux, or a user namespace.
User namespaces ([A4](04-cgroups-namespaces.md)) change the stakes most: with `hostUsers: false` in
Kubernetes, root inside the pod is an unprivileged UID on the host, and its capabilities apply only to
resources owned by the pod's own namespaces.

### Putting it together in Kubernetes

```yaml
securityContext:                     # container level
  runAsNonRoot: true
  runAsUser: 10001
  allowPrivilegeEscalation: false    # sets no_new_privs
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]                    # add back only what is proven necessary, e.g. NET_BIND_SERVICE
  seccompProfile:
    type: RuntimeDefault
```

This satisfies the Pod Security Standards' `restricted` level (the read-only root file system and the
fixed UID are extra hardening, not requirements). `restricted` also includes every `baseline` control (no
privileged containers, host namespaces, `hostPath` volumes or host ports; a short list of allowed
capabilities, Docker's defaults minus `NET_RAW`), limits volume types, and forbids running as UID 0. The
built-in Pod Security Admission controller enforces either level per namespace. Note that
`allowPrivilegeEscalation` is always true for privileged containers or those with `CAP_SYS_ADMIN`, and
`runAsNonRoot` only checks the UID at start; it does not choose one.

## Hands-on

```bash
bash labs/01-linux-internals/run-a5.sh      # about 1 minute; reuses handbook-linux-lab:1
```

Commands to know:

```bash
grep -E 'Cap|Seccomp|NoNewPrivs' /proc/<pid>/status    # capability sets, seccomp mode, filters, no_new_privs
capsh --decode=00000000a80425fb                         # decode a capability mask
getpcaps <pid>; getcap /usr/bin/ping                    # a process's capabilities; a file's capabilities
cat /sys/kernel/security/lsm                            # active LSMs
docker info --format '{{json .SecurityOptions}}'        # what the runtime applies
strace -f -e trace=%process,mount,unshare <cmd>         # find the syscall that returned EPERM
ausearch -m avc -ts recent; aa-status                   # SELinux denials; AppArmor profiles
kubectl label ns <ns> pod-security.kubernetes.io/enforce=restricted
```

Break-it exercises (predict first; details on the [lab page](../labs/linux-internals.md)):

1. Run the setuid test with `--cap-drop ALL --cap-add SETUID --cap-add SETGID` (setpriv needs those two
   to switch user) instead of no-new-privileges. Does user 1000 still become euid 0? Which capabilities
   does it have, and what can it do as euid 0?
2. Give a container `--cap-add SYS_ADMIN` and `--security-opt seccomp=unconfined`, and try to mount the
   host's disk (list block devices first). What stops you, and what would not?
3. Write a seccomp profile with `"defaultAction": "SCMP_ACT_ERRNO"` that allows only what `echo hello`
   needs (`strace -c` lists the calls).
4. As user 1000 without `no-new-privileges`, which setuid binaries exist in the image
   (`find / -perm -4000`)?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| `Operation not permitted` on a privileged operation | Missing capability | `strace` shows `EPERM` on the call; `CapEff` lacks it | Add the specific capability, or redesign; not `SYS_ADMIN` |
| Works with `--privileged`, fails without | Needed a capability, device or syscall | Narrow down with `--cap-add`, seccomp off, `--device` one at a time | Grant the minimum found |
| `Bad system call`, exit 159 | Seccomp `KILL` action | Exit code; audit log | Allow the call in the profile |
| `Operation not permitted` from a syscall although root | Seccomp `ERRNO` action | Same call works with seccomp off (in a test) | Adjust the profile |
| `Permission denied` with correct file modes | SELinux or AppArmor denial | `ausearch -m avc`; `dmesg` AppArmor lines | Relabel (`:Z`), fix context or profile |
| Non-root container still reaches root | setuid binary and no `no_new_privs` | `find / -perm -4000`; `NoNewPrivs: 0` | `allowPrivilegeEscalation: false`; remove setuid binaries |
| Pods run without seccomp | No profile set and no kubelet default | `Seccomp: 0` in the pod's processes (on a host without an outer filter) | `RuntimeDefault` per pod, or kubelet `seccompDefault` |
| Pod rejected by admission | Pod Security Admission level | Event message names the field | Fix the `securityContext`, or an exemption with review |

## Trade-offs and alternatives

- **Drop all capabilities or keep Docker's defaults.** Dropping all removes `CAP_NET_RAW`,
  `CAP_DAC_OVERRIDE` and friends at the cost of finding the few a service really needs. Default: drop
  all, add back with justification.
- **RuntimeDefault or a custom seccomp profile.** Custom profiles reduce attack surface further but
  break on runtime upgrades and new code paths; the runtime default is maintained for you. Default:
  RuntimeDefault everywhere, custom profiles for high-risk workloads.
- **Privileged containers.** Some infrastructure needs host access (CNI agents, storage drivers, node
  monitoring). Default: no privileged pods outside a few system namespaces, each one reviewed, using
  specific capabilities and host paths instead of `privileged: true` where possible.

## Production concerns

- **Pod Security Admission** at `restricted` for application namespaces, `baseline` at least elsewhere.
- **Kubelet `seccompDefault`** so pods without a profile still get RuntimeDefault.
- **Non-root images** (a numeric `USER` in the Dockerfile) and no setuid binaries.
- **An exception process** for capabilities and privileged pods, with expiry.
- **Runtime detection** (Falco, Tetragon, cloud runtime security) for the behaviour these controls are
  meant to prevent.

## Common misconceptions

- **"Root in a container is the same as root on the host."** It has 14 of 41 capabilities and a seccomp
  filter by default; but that is still a lot (it owns root's files on shared volumes), and `--privileged`
  removes almost all of it.
- **"A non-root user cannot become root in a container."** A setuid-root binary did exactly that, unless
  `no_new_privs` was set.
- **"Ports below 1024 need root."** Not in Docker containers, where the unprivileged port start is 0.
- **"seccomp is the same as capabilities."** Capabilities gate privileged operations; seccomp filters
  any system call, privileged or not.
- **"`CAP_SYS_ADMIN` is just one more capability."** It is close to full root.
- **"If SELinux causes problems, disable it."** Relabel or fix the policy; it is often the only thing
  separating containers' files.

## Interview section

### Say it out loud (about 60 seconds)

> Root's power is split into about 40 capabilities. A default Docker container's root has 14 of them,
> including NET_RAW and DAC_OVERRIDE; a non-root user has none effective but keeps the 14 as its bounding
> set; drop ALL empties even that; privileged gives all 41 and removes the seccomp filter. Missing
> capabilities show as EPERM: in a lab, creating an interface needed NET_ADMIN, and mounting worked only
> with SYS_ADMIN, which is close to full root. no_new_privs stops exec from gaining privileges: a setuid-root
> binary made user 1000 root, except with no-new-privileges. Seccomp filters system calls: the default
> profile blocked creating a user namespace, and custom profiles turned mkdir into EPERM and uname into a
> SIGSYS kill, exit 159. AppArmor or SELinux add mandatory access control on top. In Kubernetes:
> runAsNonRoot, drop ALL, allowPrivilegeEscalation false, RuntimeDefault seccomp, plus a read-only root.

### Fundamental

**Q1. What can root inside a default Docker container do that a normal user cannot?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** capabilities and container defaults.

**Strong answer.** It holds 14 capabilities: among them `CAP_CHOWN`, `CAP_DAC_OVERRIDE` (ignore file
permissions), `CAP_FOWNER`, `CAP_SETUID`/`CAP_SETGID`, `CAP_NET_RAW` (raw sockets) and
`CAP_NET_BIND_SERVICE`. It cannot configure networking (`CAP_NET_ADMIN`), mount file systems (`CAP_SYS_ADMIN`,
and Docker's seccomp profile allows mount only with it), load modules, or trace processes with other
credentials (`CAP_SYS_PTRACE`; tracing its own processes is allowed on modern kernels). In a lab, creating a network
interface and mounting a tmpfs both failed with EPERM until the specific capability was added. A non-root
user in the same container had no effective capabilities at all.

**Follow-ups.** *What does `--privileged` add?* All 41 capabilities, all devices, no seccomp filter from
Docker, writable `/sys`. *Why keep NET_RAW?* Historically for ping; it also allows spoofed packets.
Docker and containerd 2.x now let ping work through ICMP datagram sockets (`ping_group_range`), and the
baseline Pod Security Standard does not allow adding `NET_RAW`.

**Weak answer:** "Everything, it is root."

</details>

**Q2. What is no_new_privs and why does Kubernetes expose it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** privilege escalation through exec.

**Strong answer.** A per-process flag, inherited by children and impossible to clear, that makes `exec`
ignore setuid and setgid bits and file capabilities. Without it, a non-root process that finds a
setuid-root binary becomes root: in a lab, user 1000 running a setuid copy of `id` got euid 0, and with
`no-new-privileges` it stayed 1000. Kubernetes exposes it as `allowPrivilegeEscalation: false`, which the
restricted Pod Security Standard requires (it cannot be false for privileged containers or those with
`CAP_SYS_ADMIN`). It is also required before an unprivileged process can
install a seccomp filter.

**Follow-ups.** *Does it stop a process that is already root?* No; it prevents gaining privileges.
*Other defence?* No setuid binaries in the image.

**Weak answer:** "It prevents running as root."

</details>

### Senior

**Q3. Why is CAP_SYS_ADMIN called the new root, and what do you do when a workload asks for it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** capability risk assessment.

**Strong answer.** It gates a huge range of operations: mounting file systems, many namespace
operations, swap, quotas, and dozens of administrative system calls. With it (and especially with seccomp
off), a container can mount the host's disk or otherwise reach host resources, so it is close to full
root on the node; Docker's default seccomp profile even relaxes some restrictions when the capability is
present. In a lab, mounting a tmpfs failed by default and worked with only `SYS_ADMIN` added. When a
workload asks for it, I find out what operation it actually needs (`strace` for the failing call), and
prefer a narrower capability, a different design (an init container, a CSI driver, a device plugin), or a
sandboxed runtime; if it really needs it, it gets a dedicated namespace, reviewed exception and runtime
monitoring.

**Follow-ups.** *Examples of narrower capabilities?* `NET_ADMIN` for network setup, `SYS_PTRACE` for
debuggers, `BPF` and `PERFMON` instead of `SYS_ADMIN` for eBPF tools on recent kernels. *What else makes a
pod effectively privileged?* Host PID or network namespaces, host path mounts of `/`, the container
runtime socket.

**Weak answer:** "Just add it if the app needs it."

</details>

**Q4. A container fails with "Operation not permitted" only in production. How do you find out
whether it is a capability, seccomp or an LSM?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** a systematic debugging method.

**Strong answer.** First find the failing system call: `strace -f` on the process (or an ephemeral debug
container with ptrace allowed) shows which call returned EPERM or EACCES. Then compare the environments:
`/proc/<pid>/status` gives capability sets, seccomp mode and `NoNewPrivs`; `cat
/sys/kernel/security/lsm` and the audit log (`ausearch -m avc` for SELinux, kernel messages for AppArmor)
show LSM denials. A capability problem is an EPERM on a privileged operation with the capability missing
from `CapEff`; a seccomp `ERRNO` rule gives EPERM on any call, privileged or not, and disappears in a test
without the profile; an LSM denial is logged and usually EACCES ("Permission denied") with correct file
modes. In a lab, a custom profile made `mkdir` fail with "Operation not permitted" even for root, which
looks exactly like a permission error until you test without the profile.

**Follow-ups.** *Why only in production?* Different runtime defaults: a kubelet `seccompDefault`, SELinux
enforcing on production hosts, or Pod Security settings. *How do you test safely?* Reproduce in a
non-production namespace with one control relaxed at a time.

**Weak answer:** "Run it privileged and see if it works."

</details>

### Staff

**Q5. Define the default runtime security baseline for all workloads on your platform.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** turning mechanisms into an enforceable standard.

**Strong answer.** Pod Security Admission `restricted` on application namespaces: non-root user, all
capabilities dropped (`NET_BIND_SERVICE` allowed back), `allowPrivilegeEscalation: false`, RuntimeDefault
seccomp; plus read-only root filesystems and no service-account token unless needed. Kubelet
`seccompDefault` so nothing runs unconfined by accident. AppArmor or SELinux enforcing on nodes with the
runtime's default profiles. Images built non-root without setuid binaries, checked in CI. Exceptions
(privileged agents, `NET_ADMIN` for network plugins) live in labelled system namespaces with a reviewed
exception and expiry, monitored by a runtime detector. User namespaces (`hostUsers: false`) where the
workload allows, and sandboxed runtimes for untrusted code. Measured adoption: percentage of pods at
`restricted`, number of exceptions.

**Follow-ups.** *How do you roll it out without breaking teams?* Audit and warn modes of Pod Security
Admission first, then enforce per namespace. *What about third-party charts?* Policy reports and
vendor-specific exceptions.

**Weak answer:** "Use a security scanner."

</details>

More entries: [interview bank, Linux](../interview-bank/linux.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Capability sets | effective, permitted, inheritable, bounding (ceiling), ambient; `/proc/<pid>/status`, `capsh --decode` |
| Docker default (measured) | root: 14 capabilities (`a80425fb`); user 1000: 0 effective, 14 bounding; `--cap-drop ALL`: 0; `--privileged`: 41 |
| Missing capability | `EPERM`: interface needs `NET_ADMIN`; chown needs `CHOWN`; mount worked only with `SYS_ADMIN` (capability and seccomp both) |
| Low ports | `ip_unprivileged_port_start` is 0 in Docker containers (not on the host network); containerd 2.0+ too |
| no_new_privs (measured) | setuid-root `id` as user 1000: euid 0; with the flag: stays 1000 |
| seccomp (measured) | default profile (about 44 calls disabled) blocks `unshare --user`; `ERRNO` → EPERM; `KILL_PROCESS` → SIGSYS, exit 159 |
| LSMs | AppArmor (paths), SELinux (labels, `container_t`, MCS); check `/sys/kernel/security/lsm` |
| Kubernetes (restricted) | `runAsNonRoot`, `capabilities.drop: [ALL]`, `allowPrivilegeEscalation: false`, `seccompProfile: RuntimeDefault`; plus `readOnlyRootFilesystem` as extra hardening |

```text
grep -E 'Cap|Seccomp|NoNewPrivs' /proc/PID/status    capsh --decode=MASK    getcap FILE    ausearch -m avc
```

## Self-check

<details markdown="1"><summary>1. Why did user 1000 have no effective capabilities but a bounding set of 14?</summary>

Exec by a non-root user of an ordinary file grants no capabilities; the bounding set is the ceiling that
a setuid or capability-bearing file could still reach.

</details>

<details markdown="1"><summary>2. Why did the setuid id show euid 0 by default but not with no-new-privileges?</summary>

The setuid bit raises the effective UID on exec; `no_new_privs` makes exec ignore it.

</details>

<details markdown="1"><summary>3. Why did unshare --user fail by default and work with seccomp off?</summary>

Docker's default seccomp profile blocks namespace-creating calls unless the container has
`CAP_SYS_ADMIN`.

</details>

<details markdown="1"><summary>4. What does exit status 159 mean?</summary>

Killed by SIGSYS (31): a seccomp filter's kill action.

</details>

<details markdown="1"><summary>5. Why could user 1000 bind port 80?</summary>

Docker sets `net.ipv4.ip_unprivileged_port_start` to 0 inside containers.

</details>

<details markdown="1"><summary>6. What three settings make a pod's processes unable to regain privileges?</summary>

A non-root user (`runAsUser` with a non-zero UID, checked by `runAsNonRoot`), `capabilities.drop: [ALL]`
(empty bounding set) and `allowPrivilegeEscalation: false` (`no_new_privs`).

</details>

## Sources

- `capabilities(7)`, `seccomp(2)`, `prctl(2)` (`PR_SET_NO_NEW_PRIVS`), `proc(5)`. <https://man7.org/linux/man-pages/man7/capabilities.7.html>
- Linux kernel documentation: no_new_privs; seccomp filter; LSM. <https://docs.kernel.org/userspace-api/no_new_privs.html>
- Docker documentation: runtime privilege and Linux capabilities; seccomp security profiles; AppArmor. <https://docs.docker.com/engine/security/seccomp/>
- Kubernetes documentation: security context; Pod Security Standards; seccomp; AppArmor. <https://kubernetes.io/docs/concepts/security/pod-security-standards/>
- SELinux and containers (Red Hat documentation, `container_t`, MCS). <https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/9/html/using_selinux/>
- moby default seccomp profile. <https://github.com/moby/profiles/blob/main/seccomp/default.json>
- containerd 2.0 changes (unprivileged ports and ICMP). <https://containerd.io/docs/2.2/containerd-2.0/>
