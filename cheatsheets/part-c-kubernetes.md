# Night before: Containers and Kubernetes (Part C)

Sections are added as each Part C chapter is written. Written so far: C1, C2.

## C1 Container images

**The 60-second version.** Index → manifest per platform → config + layers, each a blob named by its
SHA-256, so the top digest pins everything. Tags move; deploy and sign digests. Layers only add: a later
delete is a whiteout, the bytes stay. overlayfs stacks read-only layers under one writable layer; opening
a file for writing copies the whole file up. Data goes on volumes.

| | |
|---|---|
| busybox (measured) | index of 17 (9 platform images + 8 attestations); one 2.2 MB layer |
| Layer digest / diff_id | compressed / uncompressed |
| Tag moved (measured) | second push changed `demo:v1`; first digest still pullable |
| Delete later (measured) | 23.2 MB vs 2.2 MB; top layer `.wh.big.bin` |
| overlay (measured) | 2-byte append copied 10 MiB; delete = char device 0:0; opaque xattr |
| Registry API | `/v2/<name>/manifests/<ref>`, `/v2/<name>/blobs/<digest>` |

```text
docker buildx imagetools inspect --raw IMG    crane digest IMG    docker save IMG -o x.tar    docker diff CTR
```

## C2 Runtimes

**The 60-second version.** kubelet → CRI → containerd → one shim per pod → runc, which sets up and exits.
The shim parents the processes, so containerd can restart. A pod is a sandbox first: pause holds net, ipc
and uts; containers join by namespace path. Kill pause and the pod is rebuilt with a new IP. User
namespaces map pod root to an unprivileged node UID; gVisor and Kata stop sharing the kernel.

| | |
|---|---|
| Docker (measured) | containerd namespace `moby`; shim parent pid 1; no runc process |
| runc (measured) | `create` → `runc init` waiting; `start` execs in the same PID |
| Pod (measured) | pause + 2 containers under one shim; net/ipc/uts shared, pid/mnt not |
| containerd restart (measured) | container PIDs unchanged, 0 restarts |
| Kill pause (measured) | `SandboxChanged`, new sandbox in about 3 s, new IP |
| `hostUsers: false` (measured, GA) | uid 0 = 3630759936 on the node, 65536 IDs (another run: 1287454720) |
| Rootless (measured) | `0 1000 1`; root-owned file 65534, not writable |
| Missing handler (measured) | `FailedCreatePodSandBox`: no runtime for "..." is configured |

```text
crictl pods / ps / inspectp / inspect / logs    ctr -n k8s.io containers ls    journalctl -u containerd
```
