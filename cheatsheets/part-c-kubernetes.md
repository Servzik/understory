# Night before: Containers and Kubernetes (Part C)

Sections are added as each Part C chapter is written. Written so far: C1 to C17, C21, C22, C24, C25, C18 to C20, C23, C26, C27.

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

## C4 API server

**The 60-second version.** authn (401) → APF (429) → authz (403) → mutating → schema (422) →
validating → etcd with a new resourceVersion. Watches are served from the watch cache; resume from the
last resourceVersion, relist on 410. Stale writes get 409; server-side apply tracks field owners.

| | |
|---|---|
| No token / bad token (measured) | 403 `system:anonymous` / 401 |
| Admission (measured) | mutation's label let the object pass validation; bad name failed schema first |
| Policy denial (measured) | 422 Invalid |
| 410 (measured) | after an API server restart: `too old resource version: 553 (569)` |
| SSA (measured) | `conflict with "team-a": .data.replicas` |
| APF (measured) | 3 seats: 292 of 300 rejected, `retry-after: 1`; other identity: 0 |
| Audit | first matching rule; None, Metadata, Request, RequestResponse |

```text
kubectl get -v=6    kubectl get --raw '...?watch=1&resourceVersion=RV'    --dry-run=server    apply --server-side
kubectl auth can-i --as    kubectl get flowschemas,prioritylevelconfigurations    /metrics apiserver_flowcontrol_*
```

## C5 etcd

**The 60-second version.** Raft: one leader, writes commit on a majority's fsynced WAL; 3 survive 1, 5
survive 2. Leader loss costs about one election timeout. No quorum: writes and linearizable reads time
out. Every write is a revision (the resourceVersion); compaction drops history, defrag returns space,
per member. Quota hit: NOSPACE, then compact, defrag, disarm. Restore makes a new cluster.

| | |
|---|---|
| Leader kill (measured) | new leader after about 1.1 s (1,047 to 1,563 ms over runs); writes OK with 2 of 3 |
| 1 of 3 left (measured) | writes and default reads time out; "no leader"; serializable read stale |
| History (measured) | file 5.4 MB after delete and compact; defrag 41 kB on that member only |
| Quota (measured) | 8 MiB: NOSPACE; delete OK; writes fail until `alarm disarm` |
| Restore (measured) | new cluster ID, the snapshot's (older) revision |
| Disk | WAL fsync p99 < 10 ms; backend commit p99 < 25 ms |
| Kubernetes | `/registry/<resource>/<ns>/<name>`; Secret plain text without encryption at rest |

```text
etcdctl endpoint status -w table --cluster   get --rev=N   compact REV   defrag   alarm list|disarm   snapshot save
```

## C6 Scheduler

**The 60-second version.** Filter (requests against allocatable, taints, required affinity, strict
spread), score (preferences), reserve, bind. Nothing fits: preemption, else Pending with a reason per
node. Only requests count; running pods never move.

| | |
|---|---|
| Pending (measured) | "1 untolerated taint, 3 Insufficient cpu"; `scheduler_unschedulable_pods{plugin}` |
| Affinity (measured) | required + no match: Pending; preferred: runs anyway |
| NoExecute (measured) | evicted at once; `tolerationSeconds: 10`: 10 s; node failure 50 s + 300 s |
| Spread (measured) | tainted zone, default policy: 1/1/0 + 4 Pending; Honor: 3/3/0; no rebalance; plain rollout 0/3/3, `matchLabelKeys` 2/2/2 |
| Anti-affinity (measured) | one per node: 4th replica Pending |
| Preemption (measured) | 1 victim despite PDB 0; `preemptionPolicy: Never` waits |

```text
kubectl describe pod (FailedScheduling)   describe node (Allocated resources)   get events --field-selector reason=Preempted
```

## C7 Controllers

**The 60-second version.** Informer (list, watch, cache) → key on a de-duplicating queue → reconcile from
current state, idempotent, write only on difference. Events say where to look; state says what to do.
Owner references drive garbage collection; finalizers hold deletion until a controller cleans up.

| | |
|---|---|
| Deployment to pods | deployment controller → ReplicaSet → ReplicaSet controller → pods → scheduler → kubelet |
| Controller manager down (measured) | 3 → 6 → 2 and a deleted pod: nothing; on restart "from 3 to 2"; `generation 3, observedGeneration 1` |
| Leader Lease (measured) | 15 s duration; standby waited 15.5 to 16.9 s from first attempt |
| Deletion (measured) | background: owner gone at once; foreground: `foregroundDeletion` until pods gone; orphan: links cut, re-created owner adopts |
| Finalizer (measured) | delete sets `deletionTimestamp`, kubectl still says "deleted"; no new finalizers; namespace `Terminating`, `NamespaceFinalizersRemaining` |
| Queue (measured) | 20 updates in 1.7 s: 20 events, 1 reconcile that changed the copy |
| Defaults | kubectl: background; API with no policy: Orphan for Jobs and ReplicationControllers (measured for a Job) |
| Owner refs | same namespace or cluster-scoped owner; a cross-namespace owner counts as absent: dependent deleted |

```text
get OBJ -o jsonpath='{.metadata.deletionTimestamp} {.metadata.finalizers}'   get ns NS -o yaml (conditions)   -n kube-system get lease
```

## C8 Kubelet

**The 60-second version.** The kubelet reconciles pods for its node through CRI; PLEG relists every
second. Delete: deadline = now + grace; preStop, then SIGTERM, SIGKILL at the deadline. PID 1 ignores
SIGTERM without a handler. Readiness removes traffic, liveness restarts, startup protects slow starts.

| | |
|---|---|
| Delete (measured) | preStop +0.2 s; SIGTERM after the hook; SIGKILL within 1 s of `deletionTimestamp`, exit 137; at least 2 s between stop signal and SIGKILL |
| PID 1 (measured) | shell without trap, bare `sleep`: full grace; trap: 0.7 s; same `sleep` not PID 1: 143 at once |
| Probes (measured) | slow liveness: 4 restarts/min; startup probe: 0; readiness: 0 restarts |
| Sidecars (measured) | app waits for the sidecar's startup probe; sidecar preStop at once, SIGTERM after the app exits; Job completes |
| Node (measured) | Lease 40 s, renewed every 10 s; kubelet down: Unknown after ~50 s, taints, containers keep running |
| Eviction (measured) | ephemeral-storage limit; exit 0 → `Succeeded`, no reason |

```text
get --raw /api/v1/nodes/N/proxy/configz   .../proxy/metrics | grep kubelet_pleg   journalctl -u kubelet
```

## C9 Resources

**The 60-second version.** Request → scheduling and `cpu.weight`; CPU limit → `cpu.max` (quota per
100 ms, all threads); memory limit → `memory.max`, OOM kill of the whole container. QoS from
requests and limits sets `oom_score_adj` and eviction order.

| | |
|---|---|
| cgroup (measured) | 500m → `cpu.max 50000 100000`, pod weight 20, container weight 59; 128Mi → `memory.max 134217728` |
| Memory QoS (measured) | default kind 1.37: none; factor 0.9: `memory.high` = request + 0.9 × (limit − request); `TieredReservation`: `memory.min`/`memory.low` from requests |
| QoS (measured) | Guaranteed -997, Burstable 996 (64Mi on 16 GB), BestEffort 1000 |
| Throttling (measured) | 1-CPU limit, 4-thread bursts 0.5 s vs 0.11 s at 23% average |
| OOM (measured) | `memory.oom.group 1`: whole container; `singleProcessOOMKill`: child only |
| Resize (measured) | `--subresource resize`; CPU in place, memory restart per policy |

```text
cat cpu.max cpu.weight cpu.stat cpu.pressure memory.max memory.high memory.events   kubectl patch pod P --subresource resize
```

## C10 Workloads

**The 60-second version.** Deployment = two ReplicaSets scaled within maxSurge/maxUnavailable.
Zero-error deploys need readiness, a preStop wait and drain on SIGTERM. Stuck rollouts report
ProgressDeadlineExceeded and wait. StatefulSets: stable name, DNS, volume, ordered; a reverted template
does not fix a stuck pod. PDBs limit evictions (drains), not rollouts.

| | |
|---|---|
| Bounds (measured) | 4 replicas: 1/0 → max 5, min ready 4; 0/1 → 4/3; 25%/25% → 5/3; 2/2 → 6/2 |
| Deploy under load (measured) | no readiness 38 to 47 failed; readiness 3 to 5; + preStop 3 s: 0 in five of six runs |
| StatefulSet (measured) | stuck `db-2` after revert: delete it; drained pod Pending on a node-local PV |
| Jobs (measured) | back-off +10 s, +20 s; `FailJob` on exit 42 after 1 pod; indexed hostnames |
| PDB (measured) | minAvailable = replicas: drain blocked, 429; maxUnavailable 1: drain in 9 s |

```text
rollout status|history|undo|pause|resume   get sts -o jsonpath='{.status.updateRevision}'   drain --ignore-daemonsets
```

## C11 Cluster networking

**The 60-second version.** The model: a pod IP per pod, pod-to-pod without NAT. The runtime runs the CNI
plugin on sandbox creation (env + JSON in, JSON out): interface, IPAM address, routes. Native routing
keeps the full MTU; overlays encapsulate (VXLAN UDP 8472, 50 bytes). Per-node ranges run out silently.

| | |
|---|---|
| kindnet (measured) | `ptp` + `host-local` + `portmap`; node /32 route per pod; route per other node's podCIDR |
| MTU (measured) | native 1500 (DF 1472 ok); VXLAN 1450 (DF 1422 ok) |
| No CNI (measured) | nodes NotReady: "cni plugin not initialized" |
| IPAM (measured) | /28: 13 leases; 10 of 20 pods ContainerCreating, "no IP addresses available in range set" |

```text
cat /etc/cni/net.d/*   ip route; ip -d link   ping -M do -s 1472 IP   tcpdump -ni eth0 udp port 8472
```

## C12 Services

**The 60-second version.** EndpointSlices feed a dataplane on each node. iptables mode: KUBE-SERVICES →
KUBE-SVC (probability ladder) → KUBE-SEP DNAT; conntrack keeps each connection on its pod. Cluster policy
SNATs, Local keeps the client IP. nftables uses verdict maps; Cilium rewrites at connect().

| | |
|---|---|
| Spread (measured) | per connection: 300 curls 109/96/95 |
| Endpoint removed (measured) | live connection stays; new ones go elsewhere |
| NodePort (measured) | Cluster: a node address (gateway or node IP, by pod picked); Local: client IP, other nodes silent |
| No endpoints (measured) | REJECT, fails in 0 ms |
| 1,000 Services (measured) | iptables 15,114 nat lines, 0.46 to 0.82 s resync; nftables 5,664 lines, 0.13 to 0.16 s |
| Cilium KPR (measured) | SYN leaves the pod addressed to the backend |

```text
iptables-save -t nat | grep KUBE-SVC   nft list map ip kube-proxy service-ips   conntrack -L -d CIP   cilium-dbg service list
```

## C13 DNS

**The 60-second version.** resolv.conf: kube-dns IP, three search domains, `ndots:5`. A name with fewer
than five dots tries every search domain first (A and AAAA). CoreDNS answers cluster names from the API,
forwards the rest. No CoreDNS endpoints: instant failure. NodeLocal DNSCache answers on each node.

| | |
|---|---|
| Queries (measured, glibc) | external name 8; Service full name without dot 8; trailing dot 2; ndots:1 2; short name 2 |
| Records (measured) | ClusterIP TTL 30; headless → pod IPs; `db-0.db.NS.svc`; SRV per named port; ExternalName CNAME |
| CoreDNS at 0 (measured) | REJECT, lookups fail in 0 to 1 ms |
| NodeLocal (measured) | same nameserver IP; cluster names to CoreDNS over TCP, external names to the node's resolvers; repeat 0 queries (AAAA again after its 5 s negative TTL); cached names survive for their TTL |

```text
cat /etc/resolv.conf   getent ahosts NAME   dig SRV _port._tcp.svc.ns.svc.cluster.local   kubectl -n kube-system logs -l k8s-app=kube-dns --tail=-1
```

## C14 Ingress and Gateway API

**The 60-second version.** Ingress: host, path, TLS, the rest in controller annotations. Gateway API:
GatewayClass (provider) → Gateway (platform: listeners, certificates, `allowedRoutes`) ← HTTPRoute (app
teams: `parentRefs`) → Service; ReferenceGrant in the target namespace. Status says why. ingress-nginx
retired in March 2026; migrating changes matching behaviour.

| | |
|---|---|
| Status (measured) | Gateway `Programmed=False AddressNotAssigned` without an LB; route `NotAllowedByListeners`, `NoMatchingListenerHostname` → 404; `RefNotPermitted`, `BackendNotFound` → 500; no endpoints → 503 |
| Precedence | Exact > longest prefix > method > headers > query > oldest route > ns/name > rule order; regex implementation-specific |
| ingress-nginx (measured) | regex = case-insensitive prefix; `use-regex` host-wide (Exact → `~* ^/path`); `/x` → 301 `/x/`; forwards unnormalised paths |
| ingress2gateway (measured) | keeps that matching; warns on body size, normalisation, default TLS; CORS `*` + credentials becomes origin echo |

```text
kubectl get gateway,httproute -A   kubectl explain httproute.spec.rules.matches   ingress2gateway print --providers=ingress-nginx --all-namespaces
```

## C18 Storage

**The 60-second version.** PVC → StorageClass → provisioner (CSI CreateVolume) → PV with node or zone
affinity → bind → VolumeAttachment (attach) → kubelet stage and publish (mount). WaitForFirstConsumer for
zonal and local storage. RWO = one node, RWOP = one pod. Volumes pin pods: zone resilience comes from
replicas, not rescheduling.

| | |
|---|---|
| Pending claim (measured) | `WaitForFirstConsumer` (normal); `ExternalProvisioning` waiting (driver down); `ProvisioningFailed` (unsupported mode, restore too small) |
| Pending pod (measured) | "didn't match PersistentVolume's node affinity"; RWOP "already in-use" |
| ContainerCreating (measured) | attach timeout after 120 to 121 s with the attacher down; unmount "not found in the list of registered CSI drivers"; running pod kept its volume |
| Expansion (measured) | needs `allowVolumeExpansion`; online: PV at once, claim 62 to 75 s (three runs) later, no restart |
| Snapshots (measured) | restore = data at snapshot; clone = data at clone; ready within 1 s (two runs, 1 s polling) |
| Reclaim (measured) | Delete: gone in 2 to 3 s; Retain: Released, rebind needs `claimRef` removed |

```text
kubectl describe pvc NAME   kubectl get volumeattachment   kubectl get csinode NODE -o yaml   kubectl get volumesnapshot,volumesnapshotcontent
```

## C19 RBAC, ServiceAccounts and workload identity

**The 60-second version.** RBAC = union of rules from matching bindings, no deny. It blocks granting
what you lack unless you have `escalate`/`bind`; anything that yields another identity escalates (pods
as a stronger ServiceAccount, `serviceaccounts/token`, `impersonate`, Secrets, wildcards). Pod tokens are
projected, bound to pod and node, and die with the pod. Workload identity = a token for the cloud's
audience, verified through the cluster's OIDC discovery and JWKS.

| | |
|---|---|
| New ServiceAccount (measured) | no token Secret; can do only self-reviews, discovery, health, trust bundles |
| Escalation (measured) | escalate, bind, create pods + read token, serviceaccounts/token, impersonate, `*` on roles; `edit` has Secrets and impersonate |
| Pod token (measured) | asked 3607 s, issued for a year, `warnafter` 3607 s; rejected 6 to 7 s after the pod was gone |
| Issuer (measured) | OIDC discovery at `/.well-known/openid-configuration`, keys at `/openid/v1/jwks`; must be public for clouds |
| TokenRequest (measured) | minimum 10 min; other audience rejected by the API server |
| Legacy token (measured) | no `exp`; rejected 8 to 10 s after its Secret was deleted if just used, at once if idle |

```text
kubectl auth can-i VERB RES --as=system:serviceaccount:NS:SA   kubectl auth can-i --list   kubectl auth whoami   kubectl create token SA --audience A --duration 1h
```

## C20 Pod security and secrets

**The 60-second version.** Namespace labels `pod-security.kubernetes.io/{enforce,warn,audit}` at
`privileged`, `baseline` or `restricted`; checks pods only. A privileged pod owns its node. Secrets are
base64 and plain text in etcd until an EncryptionConfiguration (KMS v2 in production) and a rewrite.
Mounted Secrets update in about a minute; env and `subPath` never.

| | |
|---|---|
| Baseline / Restricted (measured) | baseline rejected privileged and hostPath; restricted needs no escalation, drop ALL, runAsNonRoot, seccomp |
| Surprises (measured) | relabel only warns; Deployment accepted, pods `FailedCreate` |
| Privileged pod (measured) | node fs and processes, other pods' tokens, kubelet credentials, exec into another pod via CRI |
| Encryption (measured) | `k8s:enc:aescbc:v1:key1:` for new writes; old ones after `get -o json \| replace`; prefer KMS v2 |
| Updates (measured) | volume 66 to 86 s; env, `subPath` only after a restart; immutable refused; 1 MiB limit |

```text
kubectl label ns NS pod-security.kubernetes.io/enforce=restricted --overwrite --dry-run=server   kubectl get secrets -A -o json | kubectl replace -f -
```

## C23 Upgrades and node lifecycle

**The 60-second version.** One minor at a time: API server, then controllers, then kubelets node by
node (drain first). kubelet and kube-proxy may lag three minors, never lead. `kubeadm upgrade apply` on
the first control-plane node, `kubeadm upgrade node` everywhere else, kubelets by hand. No downgrades.

| | |
|---|---|
| Skew (policy) | API servers within 1; controllers N/N-1; kubelet, kube-proxy N to N-3; kubectl ±1 |
| kubeadm (measured) | apply 171 to 195 s; single control plane: `/readyz` failing 105 to 119 s; NodePort clients 0 errors |
| Drain (measured) | refuses DaemonSet, emptyDir, unmanaged pods without flags; PDB 0 allowed: retries until `--timeout`, node stays cordoned |
| Rollback (measured) | kubeadm refused (dry runs); backups in `/etc/kubernetes/tmp`; etcd snapshot; blue-green |
| Deprecations (measured) | `Warning:` header; `apiserver_requested_deprecated_apis`; removed: `no matches for kind` |

```text
kubeadm upgrade plan   kubeadm upgrade apply vX.Y.Z   kubeadm upgrade node   kubectl drain N --ignore-daemonsets --delete-emptydir-data --timeout=10m   kubectl uncordon N
```

## C26 Disaster recovery

**The 60-second version.** State lives in etcd, the PKI (and encryption key), volumes, registries and
Git; back each up. An etcd restore rewinds everything and resurrects deleted objects; a rebuild from Git
is clean but loses non-Git state and changes the cluster's identity. Test by restoring.

| | |
|---|---|
| Snapshot (measured) | one `etcdctl snapshot save`, about 1.5 MB in about 0.4 s with exec overhead; no PKI, no PV data |
| Restore (measured) | stop static pods, `etcdutl snapshot restore` with member flags, `--bump-revision --mark-compacted`, swap data dir; API down about 33 s |
| After restore (measured) | snapshot-time state; PVC bound to an empty volume; pods with the same UIDs; a deleted ServiceAccount back with its UID, its token valid again |
| Rebuild (measured) | 41 to 43 s; empty volumes; Secrets not in Git missing; old credentials rejected |

```text
etcdctl snapshot save F   etcdutl snapshot status F -w table   etcdutl snapshot restore F --data-dir D --name N --initial-cluster N=P --initial-advertise-peer-urls P --bump-revision 1000000000 --mark-compacted
```

## C27 Troubleshooting playbook

**The 60-second version.** Find the stage where the pod stopped, then read the one field that says why:
the PodScheduled condition, the `Failed` pull event, `lastState` and the logs, the `Unhealthy` event,
the EndpointSlice, by-name versus by-IP, the node's Ready condition, `deletionTimestamp` and finalizers,
the webhook error. STATUS misleads: a crash loop read `Error`, an OOM-killed container `Running`, a pod
held by a finalizer `Error` once its container stopped.

| Symptom | Read this | Measured signature |
|---|---|---|
| Pending | PodScheduled | `0/2 nodes are available: 1 Insufficient cpu, ...`; PVC `storageclass ... not found` |
| ImagePullBackOff | `Failed` event | `... docker.io/library/busybox:1.37-doesnotexist: not found` |
| Crash loop | lastState, logs | STATUS `Error` in 120 of 120 samples; plain `logs` worked, `--previous` failed while terminated |
| Missing binary | lastState message | `StartError` exit 128, no logs |
| OOM | lastState | `OOMKilled exit 137`; STATUS `Running` after the restart |
| Config error | event | `configmap "app-config" not found`; same pod started once created |
| 0/1 Running | `Unhealthy` event | rollout stalled; old pods served |
| Refused | EndpointSlice | empty; curl exit 7 in under 1 ms |
| DNS | name vs IP | name exit 6 (curl image, about 4.8 s), IP 200 |
| NotReady | Ready condition | `NodeStatusUnknown` after 44 to 53 s, `unreachable` taints, pods `1/1 Running` but out of the endpoints |
| Will not delete | deletionTimestamp | finalizer; `Terminating` during the grace period, then `Error`, phase `Failed` |
| Namespace stuck | its conditions | `NamespaceDeletionDiscoveryFailure` from an unavailable APIService |
| Writes fail | the error | `failed calling webhook ... not found`; only within its `namespaceSelector` |

```text
kubectl describe pod P   kubectl events --for pod/P   kubectl logs P [--previous]   kubectl get endpointslices -l kubernetes.io/service-name=S
kubectl get --raw '/readyz?verbose'   kubectl debug -it P --image=busybox:1.37 --target=C   kubectl debug node/N -it --image=busybox:1.37
```

## C3 Image builds and hardening

| | |
|---|---|
| Bases (measured) | scratch 0 · distroless 0 · alpine 35 · ubuntu 92 · debian 255 findings, same binary |
| Cache | manifests first, narrow COPY, strict `.dockerignore`; keyed on content |
| Harden | non-root, read-only root, drop ALL, RuntimeDefault, no privilege escalation |
| Debug | `kubectl debug pod --image=busybox --target=app --profile=restricted`; inherits pod UID; cannot remove |

## C15 NetworkPolicy

| | |
|---|---|
| Default deny | `podSelector: {}`, `policyTypes: [Ingress, Egress]` + DNS allow (UDP/TCP 53 to kube-dns) |
| Does nothing? | missing namespace label; `policyTypes` defaulted to Ingress; another allow |
| Existing connections | implementation-defined: kindnet kept, Cilium cut |
| Beyond the API | Cilium L7 (403), toFQDNs, ingressDeny; AdminNetworkPolicy/ClusterNetworkPolicy |

## C16 Service mesh

| | |
|---|---|
| Sidecar capture | iptables in pod netns: in → 15006, out → 15001, UID 1337 exempt; proxy injected as a native sidecar |
| Ambient | ztunnel per node (L4, HBONE 15008), listening inside each pod netns; waypoint (Envoy) for L7 |
| Latency, p50 (lab, 500 qps) | no mesh 0.6 ms < ambient 1.2 to 1.5 < sidecar 1.6 to 2.8 < waypoint 3.1 to 3.3 |
| Memory (lab) | sidecar about 29 MiB per pod · ztunnel about 8 MiB per node · waypoint about 28 MiB |
| mTLS | UNSET → PERMISSIVE; STRICT refuses plaintext; no DISABLE in ambient |
| Ambient authz traps | selector + HTTP rule → ztunnel skips it (ALLOW blocks all, DENY blocks nothing); pod IP bypasses waypoint |

## C17 Multi-cluster networking

| | |
|---|---|
| Layers | connectivity (flat or gateways) · discovery · identity · policy |
| MCS API | ServiceExport → ServiceImport + EndpointSlices; `*.svc.clusterset.local` (opt-in); oldest export wins |
| Cilium Cluster Mesh | direct pod to pod; unique CIDRs and cluster IDs; one trust domain; policy per cluster |
| Istio | single or multi-network; primary/remote/external control plane; remote secrets; shared root CA |
| Cluster down | stale endpoints: TTLs, outlier detection, locality preference, short timeouts |

## C21 Extensibility

| | |
|---|---|
| CRD schema | defaults, bounds, CEL, transition rules (`oldSelf`), ratcheting; unknown fields pruned unless strict |
| Status | `/status` subresource; generation counts spec; `observedGeneration` in status and conditions |
| Reconcile | level-triggered, idempotent, `Owns()` children, write only owned fields, 409 = retry |
| Finalizers | cleanup GC cannot do; controller down = Terminating; uninstall CRs before the controller |
| Leader election | takeover after about the lease duration (16 to 17 s for 15 s) |
| Conversion | `None` relabels only; webhook down = other version unreadable, namespaces stuck |
| Admission webhook | Fail refuses when down; slow costs the timeout even with Ignore; alert on fail-open count |

## C22 Autoscaling

| | |
|---|---|
| HPA | `ceil(current x metric/target)`, 10% tolerance (per-HPA since 1.37), sync 15 s; no request = `<unknown>` |
| HPA defaults | up: +100% or +4 pods per 15 s; down: 300 s window (lab: 326 to 347 s against 75 s with a 30 s window) |
| KEDA | 0<->1 by KEDA, 1<->N by its HPA; lab: first worker 4 s, back to 0 about 30 s after the queue emptied |
| In-place resize | `--subresource resize`; CPU 0.19 s no restart; memory RestartContainer restarted once |
| VPA | InPlaceOrRecreate resized in place; keeps limit ratio (476m -> 9520m limit); min memory 250 MB |
| Nodes | CA: node groups, 50% requests/10 min; Karpenter: NodePools, consolidation, budgets 10% |

## C24 Multi-tenancy and cost

| | |
|---|---|
| Namespace gaps | API server, etcd, nodes, kernel, network without policy, cluster-scoped objects |
| Quota | requests mandatory under CPU/memory quota (LimitRange); over quota = fewer pods + event; root CA counts |
| PriorityClass | tenants can use any by default; `limitedResources` admission config or a policy |
| vcluster | own API, CRDs, version; pods on host; host namespace needs Pod Security and NetworkPolicy |
| Cost | `max(request, usage)`; idle and shared as separate lines |

## C25 Scale limits

| | |
|---|---|
| Envelope | 5,000 nodes · 110 pods/node · 150,000 pods · 300,000 containers; thresholds interact |
| SLOs | mutating and single reads p99 <= 1 s; LIST <= 30 s; pod startup <= 5 s |
| Client limits | controller manager QPS 20/burst 30 (3,000 pods: 150 s); at QPS 200: created 14 s, Running 59 s (scheduler 50) |
| Nodes cost | 500 fake nodes: idle etcd writes 85 -> about 4,600/min; 1,000 DaemonSet pods |
| LIST | 4,010 pods: 18 MB, about 3.1 s full; 0.7 s per page of 500; informers, pagination, APF |
| Services | 30 EndpointSlices for 3,000 pods; Endpoints truncated at 1,000 |
