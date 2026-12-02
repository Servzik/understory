# F10 Runtime security and hardening: Falco, Tetragon, CIS, registries

**Reading time:** 30 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [C20](../03-kubernetes/20-pod-security-secrets.md) (Pod Security Admission, what a
privileged pod can do to its node); [F3](03-kyverno-admission.md) and [F8](08-signed-image-admission.md)
(admission control).

**Progress**

- [ ] I can explain how syscall- and eBPF-based runtime tools see what a container does
- [ ] I can say what detection gives you, what enforcement gives you, and the cost of each
- [ ] I can say what runtime security sees that admission cannot
- [ ] I can respond to a compromised pod without destroying the evidence
- [ ] I can run CIS checks and read the results critically, and harden a registry

## Why this exists

Everything in Part F so far happens before a container starts: policy on code, signatures, provenance,
admission. A container that was clean at admission can still be exploited, or someone with `exec` rights
can run anything in it. Runtime security watches and controls what processes actually do. This chapter
measures it on kind (Kubernetes 1.37.0) on Docker Desktop's WSL2 kernel 6.18 (BTF present): Falco 0.45.2
with its modern eBPF probe, Tetragon 1.8.0, Pod Security "restricted" against a dropped binary, a
NetworkPolicy quarantine, and kube-bench v0.17.0. Lab: `labs/06-supply-chain/run-f10.sh`, 2026-12-02.

## Mental model

```text
 kernel   every process action is a syscall or a kernel function: open, execve, connect, ptrace ...
 eBPF     small verified programs attached to those points; CO-RE + BTF lets one build run on many kernels
 Falco    syscall events -> userspace rules engine -> alert (stdout, gRPC, Falcosidekick) -> a human or automation
 Tetragon kernel functions -> in-kernel selectors -> event, or action in the kernel (Sigkill, Override)
 detect   sees it, after or while it happens; cannot stop it
 enforce  stops it synchronously; a wrong rule breaks the application
 layers   admission (what may start) · securityContext (what the container may do) · runtime (what it does)
```

## How it actually works

### How the tools see a container (documentation and measured)

Falco's documentation describes drivers that capture syscalls: a kernel module, and the **modern eBPF
probe**, which is built into the Falco binary using CO-RE ("compile once, run everywhere"), needs a
kernel with BTF type information and the needed features (5.8 or later, possibly backported), and runs
with a small set of capabilities instead of full privilege. On the lab's kernel, Falco logged
`Opening 'syscall' source with modern BPF probe`. Tetragon also uses eBPF, attaching to kernel
functions (kprobes), tracepoints and LSM hooks, and, per its docs, can act in the kernel: its `Sigkill`
action "terminates synchronously" the process that made the matching call.

Both tools attribute events to Kubernetes objects: Falco's alerts carried the namespace, pod and
container image; Tetragon's process events carried the pod, container and workload.

### Detection: what Falco's default rules caught (measured)

Falco loaded 25 rules from its default `falco_rules.yaml`. Five attacker-like actions in a pod:

| Action | Falco alert | Did it succeed? |
|---|---|---|
| `cat /etc/shadow` | Warning: *Sensitive file opened for reading by non-trusted program* | yes |
| Copy a binary to `/tmp` and run it | Critical: *Executing binary not part of base image* | yes |
| `curl https://kubernetes.default.svc` | Notice: *Unexpected connection to K8s API Server from container* | yes |
| `find / -name id_rsa` | Warning: *Grep private keys or passwords activities found* | yes |
| `nc -e /bin/sh ...` | Warning: *Netcat runs inside container that allows remote code execution* | yes |

Alerts appeared in the log within the same second as the action. Every action still completed: detection
tells you, it does not stop anything. Two lessons from making it fire: rules have narrow conditions
(*Terminal shell in container* needs the shell to be the `exec` entrypoint with a terminal; running a
shell under `script` did not trigger it), and the default set is deliberately small; real deployments add
rules and tune exceptions for their workloads.

### Enforcement: Tetragon killing a read (measured)

A `TracingPolicyNamespaced` in namespace `shop`, adapted from Tetragon's own quickstart, hooks
`security_file_permission` and kills any process that reads `/etc/shadow`:

```yaml
--8<-- "labs/06-supply-chain/f10/manifests/kill-shadow-read.yaml"
```

| Where | `cat /etc/shadow` | `cat /etc/hostname` |
|---|---|---|
| Namespace `shop` (policy) | **killed** (exit status 137; the shell reported `Killed`) | allowed |
| Namespace `other` (no policy) | allowed, exit 0 | allowed |

Falco still reported *Sensitive file opened* for the killed attempt: the file was opened, and the kill
happened at the read check that followed. In this lab Tetragon's event stream (`tetra getevents` and the
export container) did not show the kprobe event, so the kill is shown by the exit code, not by Tetragon's
output.

Enforcement in the kernel removes the race between "alert" and "response", and it is also unforgiving:
a policy that matches a legitimate read kills the application. Roll enforcement out like admission
policy (F3): observe first with the same selectors and no action, then enforce in one namespace.

### What admission cannot see (measured)

Namespace `locked` enforced Pod Security `restricted`. A privileged pod was refused at admission
(`violates PodSecurity "restricted:latest": privileged`). Two compliant pods (non-root, all capabilities
dropped, `RuntimeDefault` seccomp, no privilege escalation) were admitted, and differed in one field:

| Pod | `cp /bin/busybox /tmp/echo && /tmp/echo ...` | Falco |
|---|---|---|
| `readOnlyRootFilesystem: false` | **ran**: `dropped binary ran` | Critical: *Executing binary not part of base image* |
| `readOnlyRootFilesystem: true` | refused: `Read-only file system` | nothing to report |

Admission judges the pod *spec*; it never sees `kubectl exec`, an exploited process, or a downloaded
payload. Two different layers covered that gap here: a container setting that made the attack impossible
(a read-only root filesystem), and runtime detection that noticed it where the setting was missing. Use
both, and remember that `exec` itself is an API permission (`pods/exec`) worth restricting with RBAC.

### Responding to a compromised pod (measured and practice)

The lab quarantined pod `web` by labelling it `quarantine=true`, matched by a NetworkPolicy with no
ingress or egress rules:

```yaml
--8<-- "labs/06-supply-chain/f10/manifests/quarantine.yaml"
```

| | Peer pod (HTTP) | API server |
|---|---|---|
| Before | 200 | 200 |
| After the label | **timeout** | **timeout** |

The pod stayed `Running`, and `kubectl exec` still worked, because exec goes through the kubelet, not
the pod network. That ordering is the point (practice): **contain, preserve, then investigate, then
recover**. Contain with a NetworkPolicy (kind's default CNI, kindnet, enforced it here) and by removing
the pod from its Service (change a selector label, as quarantining did); preserve memory and filesystem
state (the runtime's checkpoint feature, a copy of the container's writable layer, the Falco and Tetragon
events, audit logs) before anyone deletes the pod; investigate the image, the entry point and the
credentials the pod could reach (its ServiceAccount token, mounted secrets: rotate them); then redeploy
from a known-good image and fix the cause. Deleting the pod first destroys the evidence and usually lets
the controller start an identical, equally vulnerable replica.

### CIS checks with kube-bench (measured)

kube-bench ran as a Job on the kind node and evaluated the CIS Kubernetes Benchmark checks it selected
for this cluster:

| Section | Pass | Fail | Warn |
|---|---|---|---|
| Control plane security configuration | 39 | 10 | 11 |
| etcd | 7 | 0 | 0 |
| Control plane configuration | 0 | 0 | 5 |
| Worker node | 17 | 2 | 6 |
| Policies | 0 | 0 | 34 |
| **Total** | **63** | **12** | **56** |

The failures were API-server, controller-manager and scheduler flags (`--profiling` not false, no
`--audit-log-path` and related settings, no `--kubelet-certificate-authority`,
`--service-account-extend-token-expiration`), etcd data directory ownership, and kubelet file
permissions. Reading it critically: kind is a development cluster and is not configured to pass; on a
managed cluster many control-plane checks cannot be evaluated by you at all; every "policies" item is a
manual WARN (RBAC, secrets, network policies), which is where most real risk lives. Use the benchmark as a
checklist with owners, not a score.

### Registries (practice, building on earlier labs)

A registry is part of runtime security: it decides what the cluster can pull. The controls, with where
the handbook measured them: pull by **digest**, not tag (F8 and K5 showed tags moving and a denylisted
image returning by tag); **sign and verify** at admission (F8); **immutable tags** for release
repositories (Checkov flagged mutable ECR tags in F8); **scan on push and rescan daily** (F5); **least
privilege** for push (only CI, by OIDC) and **retention** with garbage collection (E7 measured registry
deletes and GC); private endpoints and pull-through caches with allowlisted upstreams, so a cluster cannot
pull arbitrary images from the internet.

## Hands-on

```bash
bash labs/06-supply-chain/run-f10.sh    # about 8 minutes; Docker, kind, kubectl, helm; KEEP=1 keeps f10
```

The kernel must have BTF (`/sys/kernel/btf/vmlinux`); the script prints the kernel version and checks.

Exercises:

1. Write a Falco rule that alerts when any process in namespace `shop` connects to port 22, and test it.
2. Change the Tetragon policy's action to observe only (remove `matchActions`), then compare the events.
3. Add `--profiling=false` to the kind control plane through a kubeadm patch and rerun kube-bench.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Falco does not start | No driver for the kernel (no BTF, no module) | Modern eBPF on BTF kernels; check the node image |
| An obvious attack produced no alert | Rule conditions are narrow (for example, entrypoint and TTY) | Test rules with real attack steps; add your own |
| Too many alerts, all ignored | Default rules not tuned for the workload | Exceptions per workload; route by severity |
| Application killed after enabling enforcement | Selector matched legitimate behaviour | Observe first, enforce per namespace, then widen |
| Deleted the compromised pod, nothing left to analyse | Evidence destroyed; a replica restarted | Quarantine with labels and NetworkPolicy, preserve first |
| CIS score "improved" with nothing safer | Fixed easy flags, ignored manual policy items | Treat manual items as owned work |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Falco (detection) | Rich default rules, low risk to apps | Sees but does not stop; alert fatigue |
| Tetragon (detection and enforcement) | In-kernel, synchronous kill or override | A wrong policy kills production; policies are low-level |
| Hardened securityContext (read-only root, no caps, seccomp) | Removes whole attack classes cheaply | Apps need writable paths declared |
| CIS benchmark scanning | Baseline and audit evidence | Mostly configuration; managed clusters hide the control plane |

## Production and senior notes

- **Prevention first, then detection, then enforcement where it is safe.** Read-only root filesystems,
  dropped capabilities, seccomp and non-root users remove most of what runtime rules then need to catch.
- **Route alerts to people and to automation** (quarantine a pod on a critical alert), and measure the
  time from alert to containment.
- **Restrict `pods/exec`**: whoever can exec into a pod can do everything the pod can.
- **Keep the node kernel in scope:** eBPF tools depend on it; upgrades are part of the security estate.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Pod Security restricted makes the pod safe." | A restricted pod still ran a dropped binary until its root filesystem was read-only (measured). |
| "Falco blocks attacks." | Every action it alerted on succeeded (measured). |
| "Delete the compromised pod immediately." | It destroys evidence; quarantine kept it running and isolated (measured). |
| "A clean CIS report means a secure cluster." | 34 of the 56 warnings were manual policy checks nobody automates. |

## Interview section

### Say it out loud (about 60 seconds)

> Runtime tools watch what processes do, through eBPF on the kernel's syscalls and functions. Falco
> detects: in a lab its default rules flagged reading /etc/shadow, a dropped binary, a pod calling the
> API server, a key search and netcat -e, and every one of those actions still succeeded. Tetragon can
> enforce in the kernel: a namespaced policy killed reads of /etc/shadow with exit 137 in one namespace and
> not another. Admission cannot see any of this: a pod that passed Pod Security restricted still ran a
> dropped binary until its root filesystem was read-only. For a compromised pod I quarantine with a
> NetworkPolicy, which cut its traffic while exec still worked, preserve evidence, rotate what it could
> reach, then redeploy.

### Fundamental

**Q1. Detection or enforcement?** Detection reports behaviour and lets it continue; enforcement stops it
(Tetragon's in-kernel Sigkill). Detection is safe to deploy widely; enforcement needs observe-first rollout.

### Senior

**Q2. What does runtime security see that admission cannot?** Everything after start: exec sessions,
exploited processes, downloaded payloads, file reads, network connections. Admission only judges the spec.

**Q3. How do you respond to a compromised pod?** Contain (NetworkPolicy, remove from Service), preserve
evidence (events, filesystem, memory if possible, logs), investigate and rotate reachable credentials,
redeploy from a known-good image, fix the cause.

### Staff

**Q4. Design runtime security for 40 clusters.** Hardened defaults enforced at admission; Falco or
Tetragon in observe mode everywhere with tuned rules; enforcement policies for a few high-confidence
behaviours per namespace; alerts routed with automated quarantine for critical ones; `pods/exec`
restricted and audited; CIS checks as tracked work; kernel versions managed for eBPF support.

## One-screen cheat sheet

| | |
|---|---|
| Falco | `driver.kind=modern_ebpf`; needs BTF; alerts in logs; detection only |
| Tetragon | `TracingPolicy[Namespaced]`, kprobe `security_file_permission`, `matchActions: [{action: Sigkill}]` |
| Admission gap | restricted pod + writable root fs ran a dropped binary |
| Harden | `readOnlyRootFilesystem`, drop ALL caps, `RuntimeDefault` seccomp, non-root |
| Quarantine | label + NetworkPolicy with no rules; exec still works |
| CIS | `kubectl apply -f job.yaml` (kube-bench); read FAILs and manual WARNs |

## Self-check

1. Falco alerted on a read of `/etc/shadow`. Did the attacker get the file?
2. Why did Falco report the open even when Tetragon killed the process?
3. Why quarantine instead of deleting the pod?

<details markdown="1"><summary>Answers</summary>

1. Yes, if nothing else stopped it: Falco detects but does not block (measured: the read succeeded).
2. The open happened before the read check where Tetragon's policy killed the process.
3. Deleting destroys the evidence and the controller recreates an identical replica; a NetworkPolicy
   cut the pod's traffic while keeping it available for investigation (measured).

</details>

## Sources

- Falco docs: Kernel event sources (kernel module, modern eBPF probe, CO-RE, kernel requirements).
  <https://falco.org/docs/concepts/event-sources/kernel/>
- Tetragon docs: Policy enforcement. <https://tetragon.io/docs/getting-started/enforcement/>; File events.
  <https://tetragon.io/docs/getting-started/file-events/>; Selectors (Sigkill, Override).
  <https://tetragon.io/docs/concepts/tracing-policy/selectors/>; quickstart policy
  `examples/quickstart/file_monitoring_enforce.yaml` (v1.8.0).
- kube-bench: Running kube-bench. <https://github.com/aquasecurity/kube-bench/blob/main/docs/running.md>
- Handbook: [C20](../03-kubernetes/20-pod-security-secrets.md), [F5](05-sbom-vuln-management.md),
  [F8](08-signed-image-admission.md), [E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md),
  [K5](../11-system-design/05-supply-chain.md).
- Handbook lab: `labs/06-supply-chain/run-f10.sh` (Falco 0.45.2, Tetragon 1.8.0, kube-bench v0.17.0, kind with
  Kubernetes 1.37.0 on WSL2 kernel 6.18; 2026-12-02).
