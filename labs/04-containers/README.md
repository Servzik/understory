# Lab: Containers

**Status: tested.** Part C1 (`run-c1.sh`, 6 checks) ran end to end on 2026-11-18 with every check passing
(Docker Desktop 29.9.3 with the containerd image store, WSL2 kernel 6.18; `busybox:1.37.0`, `registry:3`,
and a locally built Debian 13 tool image with Python 3.13 and `attr`). Part C2 (`run-c2.sh`, 8 checks)
ran end to end on 2026-11-18 with every check passing (a one-node kind cluster, Kubernetes 1.37.0,
containerd 2.3.4, runc 1.4.3; Debian's runc 1.1.15 for the by-hand sections). The part for C3 is added
with that chapter.
**Time:** about 1 minute (C1) and 3 minutes (C2) to run, 30 minutes each to read and try the break-it
exercises.
**Teaches:** C1, C2.

## Prerequisites

Docker with the containerd image store (the default in current Docker Desktop), so that `docker save`
writes the standard OCI image layout. Nothing runs on your host except `docker` and `curl`. The script
starts a throwaway registry on `127.0.0.1:5055` and removes it, and the images it builds, at the end.

C2 also needs `kind` and `kubectl`, and pulls `kindest/node:v1.37.0` and `busybox:1.37.0` (into the
cluster) from the internet. It creates the kind cluster `c2` and deletes it at the end; set
`KEEP_CLUSTER=1` to keep it.

## Part C1: images, layers and overlayfs

```bash
bash labs/04-containers/run-c1.sh
```

Files: `c1-oci.py` walks an exported layout from `index.json` down to the layers and checks every digest;
`c1-delete-later.Dockerfile` and `c1-same-step.Dockerfile` build the layer comparison; `c1-overlay.sh`
mounts overlayfs by hand in a privileged container on a tmpfs. Results:

| Section | Measured |
|---|---|
| 1. Blobs | `busybox:1.37.0`: index of 17 entries (9 platform images + 8 attestation manifests), blobs present for 2 (amd64 and its attestation); manifest, config and one layer (2,211,514 bytes gzip, 4,659,200 bytes tar); every SHA-256 matched; layer digest ≠ diff_id |
| 2. Delete later | 20 MiB written then deleted in the next step: 3 layers, 23,189,764 bytes; same step: 2 layers, 2,211,622 bytes; the last layer held only `.wh.big.bin` |
| 3. Sharing | all three images had the same layer 0 digest |
| 4. Tags | two pushes to `demo:v1` gave two digests; the tag followed the second; the first was still pullable by digest |
| 5. overlayfs | a 2-byte append copied the 10 MiB file up; a delete became a 0:0 character device; a replaced directory got `trusted.overlay.opaque=y`; lower unchanged |
| 6. Container | `docker diff`: `A /tmp/new.txt`, `D /bin/vi`; 4 overlay lowerdirs for a 3-layer image, 2 for 1-layer busybox (image layers + Docker's init layer) |

First-run lessons kept in the script: on Windows, `docker save -o` needs a Windows path (the script converts
it with `cygpath`); the container's PID comes from `docker inspect`, not `pgrep`, which can match the
helper shell's own command line.

Break it further: edit one byte of a blob and rerun `c1-oci.py`; recover a "deleted" secret from an earlier
layer; `chmod` instead of append in the overlay script; a third push under the same tag.

## Part C2: runtimes

```bash
bash labs/04-containers/run-c2.sh
```

Files: `c2-runc.sh` runs busybox with runc alone through the OCI lifecycle; `c2-rootless.sh` runs it as
uid 1000 with `runc spec --rootless`; `c2-kind.yaml` is the cluster; `c2-pod.yaml` is a two-container pod;
`c2-userns-pod.yaml` holds the `hostUsers: false` pod and a RuntimeClass with a missing handler;
`runtimes.Dockerfile` is the tool image (Debian 13 with runc, jq, procps). Results:

| Section | Measured |
|---|---|
| 1. Docker | Docker Desktop reported containerd v2.4.2 and runc 1.5.2; a `sleep` container's parent was `containerd-shim-runc-v2 -namespace moby`, whose parent was PID 1; no runc process; the shim's working directory was the bundle with `config.json` (`"args":["sleep","300"]`) and `init.pid` |
| 2. runc | `runc create`: status created, pid 29 running `runc init` in a new network namespace; `runc start`: same pid now `sleep 300`, no runc process; `kill` and `delete` removed it |
| 3. Rootless | runc as uid 1000; inside `id` root, `uid_map 0 1000 1`; a file made inside was owned by 1000; a root-owned file showed as 65534 and could not be written; no network namespace in the rootless spec |
| 4. Pod | pause and two containers under one shim; same net, ipc and uts namespaces, separate pid and mnt; container `a`'s `config.json` joins `/proc/<pause>/ns/net`; containerd logged RunPodSandbox, then CreateContainer and StartContainer per container |
| 5. containerd restart | containerd got a new PID; both container PIDs unchanged, 0 restarts |
| 6. Kill pause | new sandbox (attempt 1) in about 3 s, both containers restarted, pod IP 10.244.0.5 -> 10.244.0.6, `SandboxChanged` event |
| 7. User namespace | `hostUsers: false`: uid 0 in the pod was uid 3630759936 on the node (1287454720 in another run), 65536 IDs mapped, a separate user namespace; the API server reported `UserNamespacesSupport` with an empty stage (GA) |
| 8. Missing handler | pod Pending in ContainerCreating; `FailedCreatePodSandBox ... no runtime for "does-not-exist" is configured` |

First-run lessons kept in the script: `pgrep -f` inside `sh -c` matches the shell's own command line, so
PIDs come from `crictl inspect`; `kind load docker-image` failed for a multi-platform image in the
containerd image store (`content digest ... not found`), so the cluster pulls busybox itself.

Break it further: `shareProcessNamespace: true`; `kill -9` the pod's shim; wait between `runc create` and
`runc start`; drop `hostUsers: false` and compare UIDs.

## Teardown

Nothing to do: the C1 script removes its registry container, the images it built and its temporary files;
the C2 script deletes its kind cluster (unless `KEEP_CLUSTER=1`; then `kind delete cluster --name c2`).

## What you should now be able to explain

- Why a digest pins every byte of an image and a tag pins nothing.
- Why a file deleted in a later layer still costs space, and what a whiteout is.
- What overlayfs does on the first write to a file, on a delete and on a replaced directory.
- Why no runc process exists while a container runs, and why containers survive a containerd restart.
- What the pause container holds, and what happens to a pod when it dies.
- What root in a rootless container and in a `hostUsers: false` pod is on the host.

## Part C3: bases, build context, hardening and debugging distroless (`run-c3.sh`)

**Status: tested.** Runs 5 and 6 passed on 2026-12-02 (earlier runs exposed lab bugs: README content reused
between runs hit BuildKit's content-keyed cache, and a pipeline under `pipefail` ended the script; both fixed).

```bash
bash labs/04-containers/run-c3.sh        # about 6 minutes; KEEP=1 keeps the cluster c3
```

Builds `c3/app` on five bases from `c3/Dockerfile.base` and compares size, Syft packages, Grype findings, shell and
a hardened run; tests build-context caching with `c3/Dockerfile.copyall`, `c3/Dockerfile.narrow` and
`.dockerignore` (`c3/build-step.sh` reads BuildKit's progress output); then debugs the distroless pod
(`c3/pod.yaml`) on kind cluster `c3` with ephemeral containers, debug profiles, a root override
(`c3/debug-root.json`) and Pod Security "restricted".
