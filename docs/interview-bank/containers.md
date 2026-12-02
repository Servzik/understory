# Containers

Questions on container images, runtimes and image builds: the OCI formats, layers and overlayfs,
containerd and runc, rootless and sandboxed runtimes, and build hygiene. Each entry has a spoken
answer, a follow-up chain and the weak answer to avoid. Entries are added with each chapter.

---

### CON-01 What actually happens, byte by byte, when a node pulls an image?

`Platform, SRE · fundamental · images, registries`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The registry protocol and content addressing.

**Strong spoken answer.** The runtime resolves the reference: for a tag it asks the registry for
`/v2/<name>/manifests/<tag>`, sending `Accept` headers for the index and manifest media types it
understands, and gets back a document and its digest. If it is an index, it picks the entry for its own
platform and fetches that manifest by digest. The manifest names a config blob and the layer blobs by
digest and size; the runtime fetches only the ones it does not already have, in parallel, from
`/v2/<name>/blobs/<digest>`, verifies each against its digest, and unpacks the layers into its snapshotter.
Nothing is trusted because of where it came from; everything is checked against the digest the parent
document named. In a lab, every blob of an exported busybox image hashed to its own name, and three
images shared the same base layer by digest.

**Follow-up chain.**

1. *Why does a second pull of a similar image take seconds?* Shared layers are already present.
2. *What does a mirror need to be trusted?* Nothing extra for integrity: digests are verified; it does
   need to be available.
3. *Where do pull credentials come from in Kubernetes?* `imagePullSecrets`, the node's credential
   provider (for example for ECR), or the runtime's configuration.

**Weak answer and red flags.** "It downloads the image file."

**Chapter:** [C1](../03-kubernetes/01-container-images.md#blobs-digests-and-the-chain-from-index-to-layer).

</details>

---

### CON-02 How can a secret end up in an image even though the Dockerfile deletes it?

`DevOps, Security · fundamental · images, build`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Layers as immutable diffs, and secure builds.

**Strong spoken answer.** If one step copies or creates the secret and a later step deletes it, the secret
is in the earlier layer, and the later layer only adds a whiteout that hides it in the merged view. Anyone
who can pull the image can export it and read that layer. In a lab, a 20 MiB file deleted in the next step
stayed in its layer, and the top layer contained only a `.wh.big.bin` entry. Build arguments can leak the
same way through the image history. The fix is never to put secrets into layers: BuildKit secret mounts
(`RUN --mount=type=secret`) expose a secret to one step without writing it, multi-stage builds keep build
credentials out of the final image, and runtime secrets come from the platform. If it already happened,
the secret must be rotated; deleting the tag is not enough.

**Follow-up chain.**

1. *How would you check an image?* Export it and list each layer, or use a secret scanner on images.
2. *Is a multi-stage build alone safe?* The final stage is, but the builder stage's cache may still
   hold it, so secret mounts are still the right tool.
3. *Does squashing help?* The legacy builder's experimental `--squash` merged the new layers (BuildKit
   ignores it); copies already pushed, and the intermediate layers in the local store, still have it.

**Weak answer and red flags.** "We delete the file at the end, so it's fine."

**Chapter:** [C1](../03-kubernetes/01-container-images.md#layers-why-deleting-a-file-does-not-shrink-the-image).

</details>

---

### CON-03 How does overlayfs give each container its own file system without copying the image?

`Platform · senior · overlayfs`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The lower/upper/merged model and its costs.

**Strong spoken answer.** The image's layers are unpacked once into read-only lower directories and shared
by every container using them. Each container gets its own empty upper directory, and overlayfs presents a
merged view: a read is served from the topmost layer that has the file, writes go to upper. Opening a
file from a lower layer for writing, or changing its metadata, copies the whole file up; in a lab, appending
two bytes copied a 10 MiB file. Deleting a file creates a whiteout, a 0:0 character device in upper, and replacing a directory marks it
opaque with an extended attribute; the lower layers never change. `docker diff` lists the upper layer's
contents. So containers start fast and share disk and page cache for image files, while heavy writes
belong on volumes.

**Follow-up chain.**

1. *Why might two containers from one image use less memory than expected?* They share page cache for the
   same lower files.
2. *What is the work directory for?* Preparing files before moving them into place atomically.
3. *What happens to the upper directory when the container is removed?* It is deleted.

**Weak answer and red flags.** "Each container gets a copy of the image."

**Chapter:** [C1](../03-kubernetes/01-container-images.md#overlayfs-how-a-container-sees-one-file-system).

</details>

---

### CON-04 Walk through what happens on the node between `kubectl run` and the process running.

`Platform, SRE · senior · runtimes, CRI`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The layers of the runtime stack and their interfaces.

**Strong spoken answer.** The API server stores the pod, the scheduler binds it to a node, and that node's
kubelet sees it through its watch. The kubelet calls the CRI over gRPC: `RunPodSandbox`, in which the
runtime creates the network, IPC and UTS namespaces, has the CNI plugin configure the network and starts
the pause container; then `PullImage` if needed, and `CreateContainer` and `StartContainer` for each
container. containerd prepares an OCI bundle, a `config.json` and the unpacked root file system, and
starts one `containerd-shim-runc-v2` per pod. The shim runs `runc create`, which sets up namespaces
(joining the pause container's by path), cgroups, seccomp and the root, and leaves `runc init` waiting;
`runc start` makes it exec the command, and runc exits. The shim stays as the parent. In a lab,
containerd's log showed exactly that sequence, and `ps` showed pause and both containers under one shim
with no runc process.

**Follow-up chain.**

1. *Where would you look if the pod is stuck in ContainerCreating?* Pod events, then the containerd
   journal for the failing CRI call (often CNI or image pull).
2. *Which component picks the pod's cgroup?* The kubelet creates the pod-level cgroup under its QoS
   class; the runtime creates each container's cgroup under it.
3. *What plays the shim's role in CRI-O?* `conmon`, a small monitor process per container (or `conmon-rs`, one per pod).

**Weak answer and red flags.** "The kubelet runs `docker run`."

**Chapter:** [C2](../03-kubernetes/02-runtimes.md#the-cri-and-the-kubelet).

</details>

---

### CON-05 What is the difference between rootless containers, user-namespaced pods and sandboxed runtimes?

`Security, Platform · senior · rootless, user namespaces, gVisor, Kata`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Which boundary each option moves, and what it leaves.

**Strong spoken answer.** Rootless runs the runtime itself as an ordinary user, so the container's root
maps to that user: in a lab, runc as uid 1000 gave `uid_map 0 1000 1`, files it created were owned by
1000, and a root-owned file appeared as 65534 and could not be written. It protects the host from the
runtime and the container, at the cost of user-space networking and needing cgroup delegation.
User-namespaced pods (`hostUsers: false`) keep a root runtime but give each pod its own range of 65,536
IDs, so root in the pod was uid 3630759936 on the node. Both still share the host kernel. Sandboxed
runtimes remove or shrink that: gVisor answers system calls in a user-space kernel; Kata runs each pod in
a lightweight VM with its own kernel. The costs grow in the same order: almost none, some features and
volume types, then system-call overhead or a VM's memory and start time.

**Follow-up chain.**

1. *Which would you pick for untrusted code?* A sandboxed RuntimeClass on dedicated nodes, enforced by
   admission.
2. *Why do some distributions restrict unprivileged user namespaces?* Creating them exposes kernel code
   paths that have been a source of privilege-escalation bugs.

**Weak answer and red flags.** "Rootless means the container can't hurt the host."

**Chapter:** [C2](../03-kubernetes/02-runtimes.md#user-namespaces-and-rootless-containers).

</details>

---

### CON-06 Every container in one pod restarted at the same moment and the pod got a new IP. What happened?

`SRE · senior · pod sandbox, debugging`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** That the pod sandbox is a separate object from its containers.

**Strong spoken answer.** That is the signature of a sandbox restart, not of the application: the pause
container, which holds the pod's network namespace, died or the sandbox was lost, so the kubelet killed
the containers, created a new sandbox and started them again. The new network namespace usually gets a
new address from the CNI's IPAM. In a lab, killing pause gave a `SandboxChanged` event ("Pod sandbox changed, it will
be killed and re-created"), a new sandbox with attempt 1 in about 3 seconds, a restart count of 1 for both
containers and a new pod IP. I would look at the pod's events, `crictl pods` for the old and new sandbox,
the node's uptime and the containerd journal around that time (a dead shim takes the sandbox with it; an
OOM kill of pause is unlikely, as containerd sets its `oom_score_adj` to -998).

**Follow-up chain.**

1. *What else causes SandboxChanged?* Anything that loses the sandbox, for example a node reboot or a
   runtime that lost the sandbox's network state.
2. *Who notices the old IP is gone?* The EndpointSlice controller updates endpoints when the pod's IP
   changes.

**Weak answer and red flags.** "The app crashed twice."

**Chapter:** [C2](../03-kubernetes/02-runtimes.md#the-pod-sandbox-and-the-pause-container).

</details>

### CON-07 Your Go service's image has 255 known vulnerabilities. What do you do?

`DevOps, Security · senior · base images`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing where findings come from.

**Strong spoken answer.** Look at which packages they are in. For a statically linked Go binary they come from
the base image, not the code. In a handbook lab the same binary had 255 findings on debian:12-slim, 92 on
ubuntu:24.04, 35 on alpine:3.22 and 0 on distroless static or scratch, where Syft listed 7 and 2 packages. So I move
to a multi-stage build with a distroless or scratch runtime, pinned by digest and rebuilt on a schedule, keep the
service non-root with a read-only root, and debug through ephemeral containers rather than a shell in the image.

**Follow-up chain.**

1. *What breaks on scratch?* No CA certificates, time-zone data or users unless you add them; distroless static includes them.

**Weak answer and red flags.** "Run apt-get upgrade in the Dockerfile."

**Chapter:** [C3](../03-kubernetes/03-image-builds-hardening.md).

</details>

### CON-08 How do you debug a distroless pod in a namespace with Pod Security "restricted"?

`SRE, Platform · senior · debugging`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Ephemeral containers and their limits.

**Strong spoken answer.** `kubectl exec` fails because there is no shell. `kubectl debug` adds an ephemeral
container; with `--target` it shares the app's process namespace, so I can see the process, its open files and
its network. In a lab it inherited the pod's non-root UID: even the sysadmin profile's privileged container could
not read the app's root through /proc, and only an explicit runAsUser 0 could. In a restricted namespace only
`--profile=restricted` was admitted; general, sysadmin and root were refused. Ephemeral containers also cannot be
removed until the pod is deleted. So I rely first on logs and metrics, then a restricted debug container, and a
break-glass path for the rare case that needs root.

**Follow-up chain.**

1. *Why not add a shell to the image?* It is permanent attack surface for an occasional need; distroless offers debug tags if needed temporarily.

**Weak answer and red flags.** "Exec in and install curl."

**Chapter:** [C3](../03-kubernetes/03-image-builds-hardening.md).

</details>
