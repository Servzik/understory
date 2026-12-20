# C2 Runtimes: runc, containerd, CRI and rootless

**Reading time:** 25 minutes · **Priority:** P0 · **Last verified:** 2026-11-18
**Prerequisites:** [A4](../01-foundations/04-cgroups-namespaces.md) (namespaces, cgroups),
[A5](../01-foundations/05-capabilities-seccomp-lsm.md) (capabilities, seccomp),
[C1](01-container-images.md) (images).

**Progress**

- [ ] I can trace a pod from the kubelet through the CRI, containerd and the shim down to runc
- [ ] I can say what the pause container holds and what happens when it dies
- [ ] I can explain user namespaces, rootless containers and sandboxed runtimes, and what each does not protect against
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

"Container runtime" covers at least four different programs, and incidents happen at each layer: a node
whose containerd restarts during an upgrade, a pod that loses its IP because its sandbox was rebuilt, a
RuntimeClass that names a handler the node does not have, a security review asking whether root in a pod
is root on the node. The removal of dockershim from Kubernetes 1.24 made the layers visible to everyone,
and interviewers use them to check whether you know what actually runs your process.

## Mental model

Each layer speaks one interface to the next, and only the bottom one touches the kernel:

```text
kubelet ──CRI (gRPC: RunPodSandbox, CreateContainer, StartContainer, PullImage...)──▶ containerd (or CRI-O)
   containerd ──shim API (ttrpc)──▶ containerd-shim-runc-v2   one per pod under the CRI; parent of each container's init
      shim ──runc CLI (create, start, exec, kill, delete...)──▶ runc   exits once the process runs
         runc ──clone, unshare, setns, cgroups, seccomp, pivot_root, execve──▶ the kernel
```

A **bundle** (a `config.json` in the OCI runtime spec format plus a root file system) is all runc needs.
containerd prepares the bundle from the image and the CRI request, the shim calls runc and then stays as
the parent that holds stdio and the exit status, and runc sets up namespaces and cgroups and execs the
process. A Kubernetes pod is a **sandbox** first: a tiny `pause` container whose only job is to hold the
network, IPC and UTS namespaces that every container in the pod then joins. A sandboxed runtime such as
Kata Containers replaces the shim layer (`containerd-shim-kata-v2`), not only runc.

The lab follows a `docker run` container on Docker Desktop's VM, runs runc by hand (as root and as an
ordinary user), and breaks a one-node kind cluster (Kubernetes 1.37.0, containerd 2.3.4, runc 1.4.3).
All outputs are from tested runs (the user-namespace output is from a second run).

## How it actually works

### From docker run to runc

Docker has the same lower layers as Kubernetes: dockerd calls containerd (in containerd namespace `moby`),
which starts a shim. Following a running `sleep 300` container from a privileged container that sees the
VM's PID namespace:

```text
container pid 7308 runs: sleep 300
its parent 7285 runs: /usr/bin/containerd-shim-runc-v2 -namespace moby -id d4a19eef2a23... -a...
the shim's parent: pid 1
daemon:   235    15 containerd
daemon:   263    15 dockerd
processes named runc: 0
shim working directory (the OCI bundle): /run/desktop-containerd/daemon/io.containerd.runtime.v2.task/moby/d4a19eef2a23...
bundle files: bootstrap.json config.json init.pid log log.json options.json rootfs runtime s shim-binary-path work
init.pid: 7308
{"ociVersion":"1.3.0","args":["sleep","300"],"namespaces":["mount","network","time","uts","pid","ipc","cgroup"]}
```

The container's parent is not dockerd or containerd but the shim, and the shim's parent is PID 1: it
detaches from containerd on purpose. No runc process exists; runc ran, set the container up and exited.
The shim's working directory is the bundle, so `config.json` there is the exact specification runc was
given (on a plain Linux host the same directory is under `/run/containerd/io.containerd.runtime.v2.task/`).
Docker 29.9.3 also asked for a time namespace.

### runc on its own

runc needs nothing but a bundle. The lab exports busybox's file system, runs `runc spec` for a default
`config.json`, changes the command and walks the container through the OCI lifecycle:

```text
--- runc spec writes a default OCI runtime config
{"ociVersion":"1.2.0","args":["sh"],"terminal":true,"namespaces":["pid","network","ipc","uts","mount","cgroup"]}
--- runc create: namespaces and cgroup set up, user process not started
{"status":"created","pid":29}
pid 29 runs: runc init
net namespace of pid 29: net:[4026532459]; ours: net:[4026532383]
--- runc start: the waiting process execs the user command
{"status":"running","pid":29}
pid 29 runs: sleep 300
processes named runc: 0
--- runc kill and delete
{"status":"stopped"}
```

`create` builds everything (namespaces, cgroup, mounts, the root) and leaves a `runc init` process waiting
inside it; `start` releases it to `execve` the real command, keeping the same PID. The split exists so
the caller has a PID and a fully built container before any user code runs, so it can attach stdio,
monitoring or cgroup changes first: `runc init` blocks on a FIFO in runc's state directory (`exec.fifo`)
until `start` opens it. OCI hooks (`createRuntime`, `createContainer`, `startContainer`, `poststart`,
`poststop`) run at fixed points of the same lifecycle. (Kubernetes does not run CNI in this gap:
containerd creates and configures the pod's network namespace first and hands runc its path.) `kill`
sends a signal, `delete` removes the state. The OCI runtime specification defines these operations
(state, create, start, kill, delete) abstractly; the command line is runc's, and crun (C), youki (Rust)
and gVisor's `runsc` follow it. The shim also uses `runc exec` (behind `kubectl exec`), `update`, `pause`
and `checkpoint`. The tool image used Debian's runc 1.1.15, an upstream end-of-life line; Docker Desktop
reported runc 1.5.2 (`docker version`) and the kind node runc 1.4.3, which shows how independently the
pieces are versioned.

### containerd and the shim

containerd is a daemon that manages images, snapshots (unpacked layers), and containers through
namespaces of its own (`moby` for Docker, `k8s.io` for the kubelet, visible with `ctr namespaces ls`).
It starts a **shim**, here `containerd-shim-runc-v2`, which calls runc, then remains as the parent (and
child subreaper) of each container's init process: it reaps them, keeps their stdin, stdout and stderr,
records the exit code, and answers containerd over a socket. Docker gets one shim per container; under
the CRI the runc v2 shim groups a pod's containers by their sandbox ID, giving one shim per pod. Because the shim, not containerd, owns the processes, containerd
can be restarted or upgraded without touching running containers. In the lab:

```text
containerd pid 132 -> 3526; container a pid 3233 -> 3233, b pid 3261 -> 3261; restart counts: 00; a still runs: sleep
```

dockerd has the same property only with `live-restore` enabled; without it, stopping dockerd stops the
containers. The shim is the weak point instead: if it dies, containerd sees its connection close, cleans
the task up and records it as exited; with one shim per pod, that takes the sandbox with it and the
kubelet rebuilds the pod. containerd 2.x also manages sandboxes through its Sandbox API and enables NRI
(Node Resource Interface) plugins by default, which can adjust containers as they are created.

### The CRI and the kubelet

The kubelet does not know about runc or shims. It speaks the **Container Runtime Interface**, a gRPC API
with two services: RuntimeService (`RunPodSandbox`, `CreateContainer`, `StartContainer`,
`StopPodSandbox`, `ExecSync`, ...) and ImageService (`PullImage`, `ListImages`, ...). containerd's CRI
plugin and CRI-O implement it. containerd logs every call; for a pod with two containers:

```text
06:24:31.503 "RunPodSandbox for name:\"two\"  uid:\"daa66e01-...\"  namespace:\"default\""
06:24:31.583 "RunPodSandbox for name:\"two\" ... returns sandbox id ...
06:24:35.973 "CreateContainer within sandbox \"48d40926d5ae...\" for container name:\"a\""
06:24:35.978 "StartContainer for \"e229ffcba957...\""
06:24:36.051 "StartContainer for \"e229ffcba957...\" returns successfully"
06:24:36.053 "CreateContainer within sandbox \"48d40926d5ae...\" for container name:\"b\""
06:24:36.111 "StartContainer for \"ea110d3ff7a1...\" returns successfully"
```

(Lines shortened.) The gap between the sandbox and the first container was the image pull. `crictl`
speaks the same API from the command line, which makes it the debugging tool on a node: `crictl pods`,
`crictl ps`, `crictl inspect`, `crictl logs`. `ctr` talks to containerd's own API and also shows
non-Kubernetes containers; `nerdctl` is a Docker-like CLI for containerd.

**Why dockershim went away.** Docker Engine never implemented the CRI, so the kubelet carried an adapter,
dockershim, that translated CRI calls into Docker API calls; dockerd then called containerd anyway. That
was an extra daemon on the node and code that the Kubernetes project had to maintain for one runtime.
It was removed in Kubernetes 1.24. Images built with Docker are OCI images and run unchanged; what broke
were things that talked to the Docker socket on nodes (log agents, Docker-in-Docker builds, monitoring),
and clusters that still need Docker Engine use Mirantis' external `cri-dockerd`.

### The pod sandbox and the pause container

`RunPodSandbox` creates the pod's shared namespaces and starts the `pause` container
(`registry.k8s.io/pause:3.10`, set as `sandbox_image` in this node's version 2 containerd configuration;
the version 3 format of containerd 2.x calls it `pinned_images.sandbox`, and CRI-O `pause_image`) inside
them. pause does nothing
but sleep and, when it is PID 1 of a shared PID namespace, reap zombies. The containers then join its
namespaces. On the kind node:

```text
3203  pause  ppid=3180 net:[4026532726] ipc:[4026532799] uts:[4026532798] pid:[4026532800] mnt:[4026532797]
3233  sleep  ppid=3180 net:[4026532726] ipc:[4026532799] uts:[4026532798] pid:[4026532802] mnt:[4026532801]
3261  sleep  ppid=3180 net:[4026532726] ipc:[4026532799] uts:[4026532798] pid:[4026532805] mnt:[4026532804]
shim: /usr/local/bin/containerd-shim-runc-v2 -namespace k8s.io -id 48d40926d5ae390fd9a21f5a8ae03ba61cac3624bcbca6a94...
a config.json: ["pid","ipc=/proc/3203/ns/ipc","uts=/proc/3203/ns/uts","mount","network=/proc/3203/ns/net","cgroup"]
```

One shim (3180, named after the sandbox ID) is the parent of all three processes: the runc v2 shim groups
a pod's containers into one shim, which saves memory on dense nodes. Network, IPC and UTS are the same
inode for all three, which is why containers in a pod reach each other on `localhost` and share a
hostname. The mount namespace is always per container, and so is the PID namespace unless the pod sets
`shareProcessNamespace: true`.
Container `a`'s `config.json` shows how the joining works: a namespace entry with a `path` tells runc to
`setns` into an existing namespace instead of creating one.

Because pause holds the network namespace, it is the pod's identity on the network. Losing it (a node
reboot, a runtime or CNI that lost the sandbox, a manual kill; an OOM kill is unlikely, because containerd
gives the sandbox an `oom_score_adj` of -998) makes the kubelet rebuild the pod:

```text
sandbox 48d40926d5ae3 -> e0ba252d58837 after about 3 s; pod IP 10.244.0.5 -> 10.244.0.6; restarts: a=1 b=1
event SandboxChanged: Pod sandbox changed, it will be killed and re-created.
```

Both containers were restarted in a new sandbox (attempt 1). The new network namespace got a new IP
here because kind's host-local IPAM handed out the next address; other IPAM may behave differently, and
anything that cached the old pod IP has to follow the EndpointSlice update. The 3 seconds is the whole
cycle to a new ready sandbox: the kubelet's pod lifecycle event generator (PLEG) relisting about every
second, killing the containers, RunPodSandbox and CNI.

### RuntimeClass and sandboxed runtimes

A **RuntimeClass** maps a name a pod can ask for (`runtimeClassName`) to a CRI **handler**, which
containerd maps to a runtime in its configuration (here only `runc`). It can also add pod overhead
(`overhead.podFixed`) and scheduling constraints (`scheduling.nodeSelector`, `scheduling.tolerations`) so
the pod lands on nodes that have the handler. A handler the node lacks fails at sandbox
creation, after scheduling:

```text
pod phase: Pending, reason: ContainerCreating
event: Failed to create pod sandbox: rpc error: code = Unknown desc ...: no runtime for "does-not-exist" is configured
```

The common reason to have a second handler is a **sandboxed runtime** that does not share the host kernel
with the workload:

- **gVisor** (`runsc`, with its own containerd shim) runs an application kernel in user space that handles the container's system
  calls, so a kernel bug in a rarely used system call is far less reachable. The costs are system-call
  and I/O overhead and incomplete compatibility with some system calls and `/proc` features.
- **Kata Containers** (its own shim, `containerd-shim-kata-v2`) runs each pod in a lightweight virtual machine (QEMU, Cloud Hypervisor or
  Firecracker) with its own guest kernel. Isolation is hardware virtualisation; the costs are memory per
  pod, slower starts, and needing virtualisation on the node (nested virtualisation in many clouds).

### User namespaces and rootless containers

A **user namespace** maps IDs inside to other IDs outside. Two separate uses:

**Rootless containers**: the runtime itself (runc, Podman, rootless Docker) runs as an ordinary user. In
the lab runc ran as uid 1000 with `runc spec --rootless`:

```text
{"uidMappings":[{"containerID":0,"hostID":1000,"size":1}],"namespaces":["pid","ipc","uts","mount","cgroup","user"]}
runc runs as: uid=1000(alice) gid=1000(alice) groups=1000(alice)
id: uid=0(root) gid=0(root) groups=0(root)
uid_map: 0 1000 1
-rw-r--r--    1 65534    65534           19 Nov 18 06:23 /rootfile/secret.txt
write refused
--- seen from outside the container
-rw-r--r-- 1 1000 1000 0 Nov 18 06:23 /srv/share/made-inside
```

The process is root inside and uid 1000 outside: a file it created is owned by 1000, and a file owned by
real root shows as 65534 (the overflow ID for unmapped owners) and cannot be written despite `id` saying
root. The rootless spec also has no network namespace: an unprivileged user cannot create veth pairs on
the host, so rootless engines use user-space networking (slirp4netns or pasta), which is slower. Resource
limits need cgroup v2 delegation to the user. Rootless limits a runtime or container escape (a runc
bug, a misconfiguration) to that user, but the host kernel is shared: a kernel exploit runs in the kernel
and gives full host root whoever started the container. Everything that user owns (SSH keys, other
containers of the same user) is exposed, and creating user namespaces itself exposes more kernel code,
which is why some distributions restrict unprivileged user namespaces.

**User namespaces for pods** (`hostUsers: false`): the runtime still runs as root, but each pod gets its
own mapping of 65,536 IDs, chosen by the kubelet so that no two pods on the node overlap:

```text
API server: kubernetes_feature_enabled{name="UserNamespacesSupport",stage=""} 1
inside: uid and uid_map: 0 0 3630759936 65536
on the node: pid 4117 Uid: 3630759936 3630759936 3630759936 3630759936; user ns user:[4026532736], node's user:[4026531837]
```

Root in the pod was uid 3630759936 on the node in this run (1287454720 in another: the kubelet picks a
free range per pod). If the process escapes the container, it is an unprivileged user on the node, with
only the "other" permission bits on node files, and capabilities it holds are only valid for resources its
own user namespace owns. The empty `stage` means the feature is GA (stable since 1.36; the gate can no
longer be turned off). The pod's image
files still appear owned by root inside, through idmapped mounts. The Kubernetes documentation asks for
Linux 6.3 or later in practice (projected service-account volumes are tmpfs, which gained idmap support
in 6.3), runc 1.2+ or crun 1.9+, and containerd 2.0+ or CRI-O 1.25+. 65,536 IDs per pod is the default;
the kubelet's `userNamespaces.idsPerPod` setting changes it, and the kubelet can take its range from a
`kubelet` entry in `/etc/subuid` and `/etc/subgid`. Pods using host namespaces (`hostNetwork`, `hostPID`,
`hostIPC`) cannot have their own user namespace, and the documentation lists unsupported volume types.

## Hands-on

```bash
bash labs/04-containers/run-c2.sh      # about 3 minutes; builds handbook-runtimes-lab:1 and a kind cluster
KEEP_CLUSTER=1 bash labs/04-containers/run-c2.sh   # keep the cluster to explore
```

Commands to know on a node:

```bash
crictl pods; crictl ps -a; crictl inspectp POD_ID; crictl inspect CONTAINER_ID; crictl logs CONTAINER_ID
crictl info                     # the runtime's CRI configuration, including runtime handlers
ctr -n k8s.io containers ls     # containerd's own view
journalctl -u containerd | grep -E 'RunPodSandbox|CreateContainer|StartContainer'
ps -eo pid,ppid,comm,args | grep -E 'shim|pause'
ls /run/containerd/io.containerd.runtime.v2.task/k8s.io/ID/   # the bundle runc was given
```

Break-it exercises (predict first; the [lab page](../labs/containers.md) lists the files):

1. Set `shareProcessNamespace: true` on the two-container pod. Which process is PID 1 in each container,
   and what happens to the PID namespace inodes?
2. Kill the shim of a pod with `kill -9`. Are the containers still running, and what does `crictl ps`
   say after containerd restarts?
3. Run `runc create` and wait before `runc start`: what does `ps` show, and in which namespace?
4. Remove `hostUsers: false` and compare the UID of the pod's process on the node.

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| All containers of a pod restarted together, often a new pod IP | Sandbox (pause) died or its network namespace was lost | `SandboxChanged` event; `crictl pods` shows a new attempt | Find why (node reboot, runtime or CNI lost the sandbox, the shim died, a manual kill) |
| Pod stuck `ContainerCreating`, `FailedCreatePodSandBox` | CNI failure, missing RuntimeClass handler, sandbox image not pullable | Event message; containerd journal | Fix the CNI or handler config; mirror the pause image for air-gapped nodes |
| Node `NotReady`, "container runtime is down" | containerd or its socket unavailable | `systemctl status containerd`, `crictl info` | Restart containerd; running containers survive (the shim) |
| `crictl ps` empty after a containerd change | Wrong endpoint or containerd namespace | `crictl --runtime-endpoint`, `ctr -n k8s.io` | Point at the right socket and namespace |
| Log agent or build broken after upgrading to 1.24+ | It used the Docker socket on nodes | Agent errors about `/var/run/docker.sock` | Read CRI log files or use the CRI; build with BuildKit or Kaniko |
| Pod with `hostUsers: false` fails to start | Kernel, runtime or file system without idmap support | Event and kubelet log | Linux 6.3+, containerd 2.0+ or CRI-O 1.25+, runc 1.2+; check the volume types |
| Node broken after a runtime change, pods flapping | Kubelet and runtime using different cgroup drivers (`systemd` vs `cgroupfs`) | Kubelet log; `SystemdCgroup` in containerd's config | Use `systemd` on systemd hosts; since `KubeletCgroupDriverFromCRI` went GA (1.34) the kubelet asks the runtime |
| Rootless container cannot bind port 80 or is slow on network | Unprivileged user; user-space networking | `sysctl net.ipv4.ip_unprivileged_port_start`; slirp4netns/pasta | Higher port, lower the sysctl, or rootful for that workload |

## Trade-offs and alternatives

- **containerd or CRI-O.** containerd is general purpose (Docker, Kubernetes, many tools) and the default
  in most managed clusters; CRI-O is built only for Kubernetes and follows its versions (OpenShift
  uses it). Both run runc or crun underneath. Default: whatever the platform ships.
- **runc or crun.** crun is smaller and starts faster; runc is the reference implementation. The
  difference rarely matters outside very high pod churn.
- **runc, gVisor or Kata.** Shared kernel and full speed, versus a user-space kernel (system-call overhead,
  compatibility gaps), versus a VM per pod (memory, start time, needs virtualisation). Default: runc with
  hardening (seccomp, non-root, user namespaces); a sandboxed RuntimeClass for untrusted or multi-tenant
  code.
- **User namespaces or rootless.** User-namespaced pods protect the node from a pod's root; rootless
  protects the host from the runtime itself, at the cost of networking and some features. They combine.

## Production concerns

- **Runtime upgrades**: containerd restarts are safe for running containers, but drain if the shim or runc
  changes behaviour you depend on; keep runc patched (runc has had container-escape CVEs, for example
  CVE-2019-5736, CVE-2024-21626, and CVE-2025-31133, CVE-2025-52565 and CVE-2025-52881 in November 2025,
  fixed in runc 1.2.8, 1.3.3 and 1.4.0-rc.3).
- **Pin and mirror the pause image** for air-gapped or rate-limited environments; it is needed for every
  pod start; pinned images are exempt from the kubelet's image garbage collection.
- **Pod density**: one shim per pod, and pause per pod, are small but real memory per pod.
- **Sandboxed runtimes need capacity planning**: RuntimeClass `overhead` so the scheduler counts the VM or
  gVisor memory.
- **Debugging access**: `crictl` on nodes (or `kubectl debug node/...`) is the runtime-level tool; make
  sure the endpoint is configured in `/etc/crictl.yaml`.

## Common misconceptions

- **"Docker runs the containers in Kubernetes."** Since 1.24 the kubelet speaks the CRI to containerd or
  CRI-O; Docker-built images still run because they are OCI images.
- **"runc stays running as the container's parent."** It exits; the shim is the parent.
- **"Restarting containerd restarts all containers."** The shim keeps them running.
- **"Rootless means safe."** It limits a runtime escape to one user, but the kernel is shared: a kernel
  exploit still gives host root.
- **"The pause container is overhead you can remove."** It holds the pod's network namespace; killing it
  rebuilds the pod, usually with a new IP.

## Interview section

### Say it out loud (about 60 seconds)

> The kubelet speaks the CRI, a gRPC API, to containerd or CRI-O. For a pod it calls RunPodSandbox, which
> creates the network, IPC and UTS namespaces and starts the pause container that holds them, then
> CreateContainer and StartContainer for each container. containerd turns that into an OCI bundle, a
> config.json and a root file system, and starts a shim per pod; the shim calls runc, which sets up
> namespaces, cgroups and seccomp and execs the process, then exits. The shim stays as the parent, so
> containerd can restart without touching containers; in a lab the container PIDs were unchanged across a
> containerd restart, while killing the pause process made the kubelet rebuild the pod with a new IP.
> Dockershim went away because Docker never implemented the CRI. User namespaces make root in a pod an
> unprivileged UID on the node; gVisor and Kata go further by not sharing the host kernel.

### Fundamental

**Q1. What does the pause container do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the pod sandbox.

**Strong answer.** A pod is a group of containers sharing namespaces, and something has to own those
namespaces independently of the application containers, which can crash and restart. The runtime starts
`pause` first, in the new network, IPC and UTS namespaces; every container then joins them, which is why
they share `localhost`, the pod IP and the hostname. pause only sleeps, and reaps zombies if the pod shares
a PID namespace. In a lab, pause and two containers had the same network, IPC and UTS namespace inodes and
different PID and mount namespaces, and the containers' `config.json` pointed at `/proc/<pause pid>/ns/net`.
Killing pause made the kubelet create a new sandbox and restart both containers, and the pod came back
with a new IP.

**Follow-ups.** *Can containers in a pod see each other's processes?* Only with `shareProcessNamespace`.
*Where does the pod IP come from?* The CNI plugin configures the sandbox's network namespace during
RunPodSandbox.

**Weak answer:** "It's a placeholder that keeps the pod paused."

</details>

**Q2. Why was dockershim removed, and what broke?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the CRI and the runtime stack.

**Strong answer.** The kubelet talks to runtimes through the CRI. Docker Engine never implemented it, so
the kubelet contained dockershim, an adapter from CRI to the Docker API, and dockerd in turn used
containerd. That was an extra daemon and hop and code the project maintained for one runtime, so it was
removed in 1.24 and nodes use containerd or CRI-O directly. Images were unaffected, since Docker builds OCI
images. What broke were tools that used the Docker socket on nodes: log and monitoring agents, builds that
mounted `docker.sock`, and scripts calling `docker ps` on nodes; the answers are CRI-aware agents,
`crictl`, in-cluster builders such as BuildKit or Kaniko, or `cri-dockerd` if Docker Engine is required.

**Follow-ups.** *How do you see containers on a node now?* `crictl ps`, or `ctr -n k8s.io`.

**Weak answer:** "Kubernetes stopped supporting Docker images."

</details>

### Senior

**Q3. containerd crashes on a node. What happens to the running pods?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the shim's role.

**Strong answer.** The containers keep running. Each pod's processes are children of a
`containerd-shim-runc-v2` process, which was reparented away from containerd and holds their stdio and
exit status; runc is not running at all. In a lab, restarting containerd changed its PID while both
containers kept the same PIDs and zero restarts. During the outage the kubelet cannot start, stop, exec
into or report on containers, and the node goes NotReady if it lasts; when containerd comes back it
reconnects to the shims. dockerd behaves differently: without `live-restore`, stopping it stops its
containers.

**Follow-ups.** *What if the shim dies?* containerd sees its connection close, cleans the task up and
records it as exited; with one shim per pod the sandbox goes too and the kubelet rebuilds the pod. *Why
one shim per pod?* Memory on dense nodes.

**Weak answer:** "All pods on the node restart."

</details>

**Q4. What does `hostUsers: false` change, and what does it not protect against?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** user namespaces as a boundary.

**Strong answer.** The pod gets its own user namespace with a 65,536-ID mapping chosen by the kubelet so
pods on a node do not overlap. Root inside is a high unprivileged UID outside: in a lab, uid 0 in the pod
was uid 3630759936 on the node. Capabilities granted to the pod apply only to resources its user
namespace owns, so an escape to the node gives an unprivileged user. It does not protect against kernel
bugs, it adds kernel code paths, and it cannot be combined with host namespaces; it needs Linux 6.3 or
later in practice, runc 1.2+ or crun 1.9+, containerd 2.0+ or CRI-O 1.25+, and supported volume types. It
is GA since 1.36. It is a strong layer for workloads that
must run as root inside, not a replacement for seccomp, dropping capabilities and running as non-root.

**Follow-ups.** *How is this different from rootless?* Rootless runs the runtime itself as a user;
`hostUsers: false` runs a root runtime but maps the pod.

**Weak answer:** "The container can't be root any more."

</details>

### Staff

**Q5. You must run untrusted customer code on a shared Kubernetes platform. How do you choose the runtime
isolation?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** threat modelling across runtime options.

**Strong answer.** Start from the threat: code that will try to escape, so the shared kernel is the
boundary to remove or shrink. Options in increasing isolation: runc with strict seccomp, no capabilities,
non-root and user namespaces (cheap, but one kernel bug from the node); gVisor, which answers system calls
in a user-space kernel (much smaller host kernel surface, with system-call overhead and compatibility
gaps); Kata or Firecracker microVMs, a guest kernel per pod behind hardware virtualisation (strongest, with
memory overhead, slower starts and virtualisation requirements). Expose them as RuntimeClasses with
`overhead` and node selectors, put untrusted tenants on dedicated node pools so a node compromise does not
reach trusted workloads, and enforce the class with admission policy so tenants cannot choose runc. Add
network policy, no service account tokens, and egress controls, because the runtime protects the node,
not the network. Measure start latency and density for the chosen option before committing.

**Follow-ups.** *Why dedicated nodes as well?* Defence in depth, and to keep noisy or hostile neighbours
off shared kernels and caches. *What do cloud providers use?* For example GKE Sandbox is based on gVisor,
AWS Lambda runs on Firecracker microVMs, and AWS has said Fargate does too.

**Weak answer:** "Containers are isolated already; use namespaces."

</details>

More entries: [interview bank, containers](../interview-bank/containers.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Stack | kubelet → CRI (gRPC) → containerd / CRI-O → shim (one per pod) → runc (exits) → kernel |
| Docker (measured) | dockerd → containerd namespace `moby` → shim (parent pid 1) → `sleep`; no runc process |
| OCI lifecycle (measured) | `create` leaves `runc init` waiting; `start` execs in the same PID; `kill`; `delete` |
| Bundle | `config.json` + root file system; in the shim's working directory |
| Pod (measured) | pause + 2 containers under one shim; net, ipc, uts shared; pid, mnt separate |
| containerd restart (measured) | container PIDs unchanged, 0 restarts |
| Kill pause (measured) | new sandbox in about 3 s, both containers restarted, new pod IP (host-local IPAM), `SandboxChanged` |
| User namespace (measured) | `hostUsers: false` (GA): uid 0 inside = 3630759936 on the node (another run 1287454720), 65536 IDs |
| Rootless (measured) | uid_map `0 1000 1`; root-owned file shows 65534, not writable; no network namespace |
| Missing handler (measured) | `FailedCreatePodSandBox`: no runtime for "does-not-exist" is configured |
| Sandboxed | gVisor: user-space kernel; Kata: VM per pod |

## Self-check

<details markdown="1"><summary>1. Why was there no runc process while the container ran?</summary>

runc only sets the container up; after `start` the init process execs the command and runc exits. The
shim is the parent.

</details>

<details markdown="1"><summary>2. What was pid 29 between runc create and runc start?</summary>

`runc init`, already inside the new namespaces, waiting to exec the user command.

</details>

<details markdown="1"><summary>3. Why did the containers survive a containerd restart?</summary>

Their parent is the shim, which is independent of containerd and keeps their stdio and exit status.

</details>

<details markdown="1"><summary>4. Which namespaces did the two containers share, and through which process?</summary>

Network, IPC and UTS, held by the pause process; their `config.json` named `/proc/<pause pid>/ns/...`.

</details>

<details markdown="1"><summary>5. Why did the pod get a new IP after pause was killed?</summary>

The network namespace belonged to the sandbox; the kubelet created a new sandbox, and the CNI plugin
(host-local IPAM here) gave it the next free address.

</details>

<details markdown="1"><summary>6. In the rootless run, why could "root" not write the root-owned file?</summary>

Inside the user namespace, uid 0 is uid 1000 outside; the file's owner is unmapped (shown as 65534), so
only the "other" permission bits apply.

</details>

## Sources

- OCI Runtime Specification: bundle, `config.json`, lifecycle and operations. <https://github.com/opencontainers/runtime-spec>
- runc documentation and `runc spec --rootless`. <https://github.com/opencontainers/runc>
- containerd documentation: architecture, runtime v2 shims, CRI plugin configuration. <https://github.com/containerd/containerd/tree/main/docs>
- Kubernetes CRI API (`cri-api`). <https://github.com/kubernetes/cri-api>
- Kubernetes documentation: container runtimes; dockershim removal FAQ; RuntimeClass; user namespaces. <https://kubernetes.io/docs/setup/production-environment/container-runtimes/>, <https://kubernetes.io/docs/concepts/workloads/pods/user-namespaces/>
- crictl (cri-tools). <https://github.com/kubernetes-sigs/cri-tools>
- gVisor documentation. <https://gvisor.dev/docs/>
- Kata Containers documentation. <https://github.com/kata-containers/kata-containers/tree/main/docs>
- Docker documentation: live restore; rootless mode. <https://docs.docker.com/engine/daemon/live-restore/>
