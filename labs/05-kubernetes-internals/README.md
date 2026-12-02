# Lab: Kubernetes internals

**Status: tested.** Part C4 (`run-c4.sh`, 8 checks) ran end to end on 2026-11-18 with every check passing
(kind with `kindest/node:v1.37.0` on Docker Desktop 29.9.3; curl and kubectl on the host, curl and jq
inside the node). Part C5 (`run-c5.sh`, 9 checks) ran end to end on 2026-11-18 with every check
passing (etcd 3.6.16 from `quay.io/coreos/etcd`, a Debian client image with the same release's
etcdctl and etcdutl, and a kind cluster whose etcd is 3.7.0). Part C6 (`run-c6.sh`, 8 checks) passed
on its first run on 2026-11-18 (a four-node kind cluster) and again after review fixes that added a
plain-rollout comparison and tighter assertions. Part C7 (`run-c7.sh`, 9 checks) passed every check
on its third run on 2026-11-18, after fixes to the script's own checks, and again on a fourth run after review fixes (one-node kind cluster, a controller in `python:3.13-alpine`). Part C9 (`run-c9.sh`, 7 checks)
passed every check on 2026-11-18 (second run of the first version; first run of the version rewritten
after review). Part C18 (`run-c18.sh`, 8 checks) passed 8/8 on its third run on 2026-11-19, after fixes
to the script, and on its fourth and fifth runs after review fixes (a three-node kind cluster with the CSI hostpath driver and the snapshot controller). Part C19 (`run-c19.sh`, 7 checks) passed 7/7 on its sixth and seventh runs
on 2026-11-19, after fixes to the script's own checks, and on its tenth and eleventh after review fixes
(a two-node kind cluster). Part C20 (`run-c20.sh`, 5 checks) passed 5/5 on its second and third runs on
2026-11-19 and again on its tenth and eleventh after review fixes (a two-node kind cluster whose API server
the script reconfigures; it refuses to run again on a kept, already encrypted cluster). Part C23
(`run-c23.sh`, 6 checks) passed 6/6 on its fifth to eighth runs on 2026-11-19 (the seventh and eighth after review fixes) (a three-node kind cluster
built from `kindest/node:v1.36.4` and upgraded to v1.37.0 with kubeadm). Part C26 (`run-c26.sh`, 3
checks) passed 3/3 on its second, third, sixth and seventh runs on 2026-11-19 (two kind clusters in turn; runs 6
and 7 after review fixes).
Later chapters add their own parts.
**Time:** about 3 (C4), 4 (C5), 5 (C6), 5 (C7), 4 (C9), 8 (C18), 2 (C19), 5 (C20), 7 (C23) and 3 (C26, about 160 s) minutes to run, 40 minutes each to read and try the break-it
exercises.
**Teaches:** C4, C5, C6, C7, C9, C18, C19, C20, C23, C26.

## Prerequisites

Docker, `kind`, `kubectl` and `curl`. The C4 script creates the kind cluster `c4` (pulling
`kindest/node:v1.37.0` if needed) with an audit policy mounted from `out/audit/`; the C5 script pulls
`quay.io/coreos/etcd:v3.6.16`, builds a client image, runs etcd containers on the Docker network
`c5net` and creates the kind cluster `c5`; the C6 script creates the four-node cluster `c6`; the C7 script creates `c7` and runs a small Python controller in it; the C9 script creates `c9` and restarts its kubelet once; the C18 script creates the three-node `c18`, clones csi-driver-host-path v1.19.0 and external-snapshotter v8.7.0 into `out/` and fetches the CSI sidecars' RBAC files (needs `git`), and stops and restarts one node container; the C19 script creates `c19` and talks to it with ServiceAccount tokens only (an empty kubeconfig in `out/`); the C20 script creates `c20`, runs a privileged pod in it, and adds an encryption configuration to its API server; the C23 script pulls `kindest/node:v1.36.4`, creates `c23` from it, copies the v1.37.0 kubeadm and kubelet out of `kindest/node:v1.37.0` into `out/bin137`, and runs a load container `c23-load` on kind's Docker network; the C26 script creates `c26`, restores its etcd from a snapshot, then creates `c26b` from the same manifests. All delete what they created at the end; set
`KEEP_CLUSTER=1` to keep the kind cluster.

## Part C4: the API server

```bash
bash labs/05-kubernetes-internals/run-c4.sh
```

Files: `c4-kind.yaml` (the cluster, with `--audit-policy-file` and `--audit-log-path` on the API
server); `audit-policy.yaml` (namespace `c4` at `RequestResponse`, nothing else); `c4-admission.yaml`
(a MutatingAdmissionPolicy adding `team=unassigned` and a ValidatingAdmissionPolicy requiring a team
label and refusing a `password` key, for namespaces labelled `c4-policy=on`); `c4-apf.yaml` (a
priority level with one nominal share that rejects instead of queuing, and a FlowSchema sending the
ServiceAccount `c4:reader` to it). Results:

| Section | Measured |
|---|---|
| 1. Authn and authz | no token 403 as `system:anonymous`; bad token 401; ServiceAccount token 403, then 200 after a RoleBinding |
| 2. Admission | server dry run returned `team=unassigned` and stored nothing; real create labelled; explicit `team=payments` kept; `password` key refused by the validating policy; a bad name failed schema validation before the policy |
| 3. Watch | after list resourceVersion 553: ADDED 555, MODIFIED 556, DELETED 557; streaming list ended with a BOOKMARK `k8s.io/initial-events-end` |
| 4. API server restart | container replaced, ready in about 2 s; watch from 553: `410 Expired, too old resource version: 553 (569)` |
| 5. Optimistic concurrency | replace with a stale resourceVersion: 409 Conflict, newer value kept |
| 6. Server-side apply | second field manager: `conflict with "team-a": .data.replicas`; `--force-conflicts` moved ownership |
| 7. APF | nominal seats 3 (`c4-tiny`) and 244 (`workload-low`); 300 parallel lists as `c4:reader`: 8 × 200, 292 × 429 with `retry-after: 1`; same burst as `c4:other`: 300 × 200 |
| 8. Audit log | forbidden list with decision `forbid`; request without labels next to the stored object with the mutated label (dry run too); policy refusal logged as 422 Invalid; 4 `ResponseStarted` events (the watches) |

First-run lessons kept in the script: error messages from the API server contain escaped quotes, so the
script strips backslashes before matching them; a burst of 300 curls from Git Bash on Windows never had
more than a few requests in flight at once (no 429s), so the burst runs inside the node; `kubectl.exe`
cannot read `/tmp` paths from Git Bash, so generated manifests go to `out/`.

Break it further: `limitResponse: Queue` on the tiny level; bookmarks on a quiet watch; the same value
applied by two field managers.

## Part C5: etcd

```bash
bash labs/05-kubernetes-internals/run-c5.sh
```

Files: `c5-etcd.sh` (helpers: start a member with its data in a named volume, run etcdctl in it, find
the leader, clean up); `etcd-client.Dockerfile` (Debian with curl and the etcd release's binaries,
since the official image has no shell); `c5-kind.yaml` (the cluster for the last section). Results:

| Section | Measured |
|---|---|
| 1. Cluster | three started members, one leader, raft term 2 |
| 2. MVCC | three puts: revisions 2 to 4, version 3; each old revision readable; a watch from 2 replayed 3 PUTs |
| 3. Leader kill | new leader 1,099 ms after the kill (1,047 and 1,563 ms in other runs; pre-candidate, candidate, leader within 5 ms); a put with 2 of 3 OK |
| 4. Quorum loss | write and linearizable read: `context deadline exceeded`; status `etcdserver: no leader`; serializable read returned the old value; after restart the timed-out write was not there |
| 5. Compaction | 500 × 10 kB to one key: file 5.4 MB, unchanged after delete and after compaction (old revision then unreadable); "in use" fell from 5.2 MB to 53 kB only after one more write; defrag of etcd1: 41 kB, the others still 5.3 to 5.5 MB |
| 6. Quota | 8 MiB quota: 782 puts, then `database space exceeded` and `alarm:NOSPACE`; delete OK; puts refused after compact and defrag until `alarm disarm` |
| 7. Snapshot | restored a single-member cluster: the keys up to the snapshot, not a key written after it; revision 507 against the original's 508; new cluster ID |
| 8. Metrics | WAL fsync mean 0.66 ms over 507 samples (all under 8 ms), backend commit 1.08 ms, `has_leader 1` |
| 9. Kubernetes | etcd 3.7.0, 360 keys under `/registry`; the Secret's value starts `k8s\0` and contains the password in plain text |

First-run lesson kept in the script: the size parser matched the heading "after defragmenting etcd1
only" instead of etcd1's row; it now matches `etcd1:2379`.

Break it further: a four-member cluster with two down; defragment the leader under write load; restore
into three members.

## Part C6: the scheduler

```bash
bash labs/05-kubernetes-internals/run-c6.sh
```

`c6-kind.yaml` creates one control plane and three workers labelled `zone-a`, `zone-b` and `zone-c`, with
`systemReserved: cpu: 30` so each node offers 2 of its 32 CPUs (about 1.5 GiB of memory). The script
reads the scheduler's metrics on port 10259 with a ServiceAccount bound to `system:monitoring`. Results:

| Section | Measured |
|---|---|
| 1. Allocatable | 32 CPUs capacity, 2 allocatable per node; 100m already requested by kindnet |
| 2. Pending | 2500m pod: `0/4 nodes are available: 1 node(s) had untolerated taint(s), 3 Insufficient cpu`; `scheduler_unschedulable_pods` by plugin NodeResourcesFit and TaintToleration |
| 3. Node affinity | required zone-d: Pending, `didn't match Pod's node affinity/selector`; preferred zone-d: Running; preferred zone-b: on zone-b |
| 4. NoExecute | no toleration evicted 0 s after the taint, `tolerationSeconds: 10` after 10 s (1 s and 11 s in the first run), unlimited toleration stayed |
| 5. Topology spread | zone-c tainted: strict 1/1/0 with 4 Pending, `nodeTaintsPolicy: Honor` 3/3/0, `ScheduleAnyway` 3/3/0; after untaint: strict 2/2/2, the others still 3/3/0; a plain rollout restart: honor 0/3/3, soft 3/0/3; a second rollout with `matchLabelKeys`: 2/2/2 |
| 6. Anti-affinity | required per hostname, 4 replicas: 1/1/1 and 1 Pending |
| 7. Preemption | priority-1000 pod preempted 1 of 3 priority-100 pods although their PDB allowed 0 disruptions; a priority-1000 pod with `preemptionPolicy: Never` stayed Pending |
| 8. Metrics | 59 scheduled and 17 unschedulable attempts, cumulative since the scheduler started |

Break it further: `minDomains: 3`; hostname spread with 7 replicas; a second high-priority pod; batch
pods without requests.

## Part C7: controllers

```bash
bash labs/05-kubernetes-internals/run-c7.sh
```

Files: `c7-kind.yaml` (one node); `c7-mirror.py` (a controller in about 150 lines of standard-library
Python: list, watch, a de-duplicating queue, a slow reconcile, a finalizer, a 15 s resync that lists
again); `c7-controller.yaml` (its namespaces, Roles and Deployment; the script loads the code into a
ConfigMap). The controller manager is stopped by moving its static pod manifest out of
`/etc/kubernetes/manifests` inside the node. Results:

| Section | Measured |
|---|---|
| 1. Deployment to pods | Deployment → ReplicaSet → 3 pods (controller owner references); events from deployment-controller, replicaset-controller and default-scheduler; pod managedFields: `kube-controller-manager` and `kubelet` (status) only |
| 2. Replacement | deleted pod replaced by a new name, 3 Running again 2.5 s later |
| 3. Controller manager stopped | Lease renewTime frozen; 3 → 6 → 2 and a deleted pod: `generation=3 observedGeneration=1`, ReplicaSet still 3, 2 pods; after restart only "from 3 to 2"; new process waited 15.5 to 16.9 s (four runs) for the lease; transitions 0 → 1 |
| 4. Garbage collection | orphan: the ReplicaSet, then the pods, without owners; re-created Deployment adopted the same 2 pods; foreground: `foregroundDeletion` until pods gone (10.5 to 11.2 s, 8 s grace); background: owner NotFound at 2 s with both pods carrying a `deletionTimestamp`, pods gone after 9.1 s; a Job deleted through the raw API with no policy: Job gone, pod still Running with no owner, warning "child pods are preserved by default when jobs are deleted"; owner uid that does not exist: dependent deleted in under a second |
| 5. Finalizers | "deleted" printed, object kept with `deletionTimestamp`; update allowed; new finalizer refused; namespace `Terminating` with `NamespaceFinalizersRemaining`, new content forbidden; gone 2 s after the finalizer was removed |
| 6. Tiny controller | copy after 2.7 to 2.8 s; 20 updates in 1.6 to 1.7 s: 20 events, 1 reconcile changed the copy (the worker took the key at once; later events queued it once more, for an "in sync" pass) |
| 7. Controller down | `s3` stuck on the finalizer; on start: listed 3, fixed all 3, no event for `s1`; 7.0 to 7.6 s including pod start |
| 8. Resync | copy edited by hand: no event; repaired by the next resync 6.6 to 6.8 s after the edit |
| 9. Metrics | `leader_election_master_status 1`; `workqueue_adds_total` per queue (replicaset 80 to 94 over runs); depth 0 in all four listed queues, depth 0 |

First-run lessons kept in the script: with `pipefail`, `kubectl get ... | grep -o NotFound || echo` printed
both words, so a helper reports existence; the drift test first waited on a pattern that also matched the
controller's start line (`"resync": 15.0`), so it no longer waits on the bare word.

Break it further: two replicas of the controller; `WORK_DELAY=0`; delete the controller and then a
source; an owner reference with a made-up uid.

## Part C9: requests, limits, QoS, throttling and OOM

```bash
bash labs/05-kubernetes-internals/run-c9.sh
```

`c9-kind.yaml` is a plain one-node cluster. The script reads each container's cgroup from the node
(`/proc/PID/cgroup` of the container's main process, found with `crictl inspect`). It edits the kubelet's
config file inside the node twice and restarts the kubelet (MemoryQoS settings in section 1b,
`singleProcessOOMKill` in section 5); on a kept cluster it restores the original file first. The
throttling section calibrates its busy loop on the machine and needs about four idle CPUs. Results
(three runs; the last, after review fixes, with sections 0 and 1b added):

| Section | Measured |
|---|---|
| 0. Settings | `memoryThrottlingFactor` not set, `memoryReservationPolicy None`, `memorySwap {}`, `cpuCFSQuotaPeriod 100ms`; InPlacePodVerticalScaling, KubeletPSI, NodeSwap, CustomCPUCFSQuotaPeriod GA, MemoryQoS and PodLevelResources beta on; `kubepods` weight 1250 (32 CPUs), `memory.max` = allocatable |
| 1. cgroup files (default) | Guaranteed 500m/128Mi: pod weight 20, container weight 59, `cpu.max 50000 100000`, `memory.max 134217728`, `oom_score_adj -997`; Burstable 250m/64Mi to 1/256Mi: 10 / 35, `100000 100000`, 268435456, 996; BestEffort: 1 / 1, `max`, `max`, 1000; no `memory.high`, `memory.min` or `memory.low`; burstable slice weight 47 = linear map of all Burstable requests (1,200m) |
| 1b. MemoryQoS settings | factor 0.9 and `TieredReservation`: Burstable `memory.high 248299520` (= request + 0.9 × (limit − request)) and `memory.low 67108864`; Guaranteed `memory.min 134217728`, no `memory.high`; BestEffort `memory.high` 0.9 × the `kubepods` ceiling |
| 2. Throttling | ten 4-thread bursts: no limit 0.11 s each, 0 throttled; 1-CPU limit 0.50 to 0.56 s (max 0.68 to 0.82 s), 51 to 55 periods throttled, 23 to 24% average use, `cpu.pressure` some +3.5 to 3.8 s, `nr_bursts 0` |
| 3. OOM | `memory.oom.group 1`; a child allocating 100 MB under 64 MiB: `OOMKilled`, exit 137, parent never printed its next line, kernel log "memory.oom.group set" |
| 4. Resize | plain update refused; CPU via `resize`: `cpu.max` 50000 → 100000, weight 35 → 59, same container, 0 restarts, generation 2/2; memory with `RestartContainer`: 1 restart; 64 CPUs on 32: 403 Forbidden |
| 5. Control | `singleProcessOOMKill: true`: `memory.oom.group 0`, `oom_kill 1`, `oom_group_kill 0`, no group-kill line, parent printed `child-exit-137`, 0 restarts |

Lessons kept in the script: with the throttling factor set, BestEffort containers also get a
`memory.high`, which the first draft expected to be `max`; the `Killed` and `child-exit-137` lines can
appear in either order; the review showed that the first version stated `memory.min` and the factor's
default without measuring them, so section 0 prints the configuration and section 1 the memory files
before and after the MemoryQoS settings.

Break it further: a 4-CPU limit; memory request equal to limit with CPU unequal; 200 MB in the burstable
pod; resizing a Guaranteed pod out of its class.

## Part C18: storage

```bash
bash labs/05-kubernetes-internals/run-c18.sh
```

Files: `c18-kind.yaml` (control plane and two workers labelled `zone-a` and `zone-b`). The script applies
the hostpath driver's manifests from the cloned repository with `kubectl` (it does not run the project's
deploy script) and pins the single-node driver to one worker. Results (runs 3 to 5, each 8/8; earlier runs used earlier versions of the script):

| Section | Measured |
|---|---|
| 0. Setup | local-path (default, WaitForFirstConsumer, Delete, no expansion); csi-hostpath-sc (Immediate, expansion); CSIDriver `attachRequired true`, `fsGroupPolicy File`; driver only in one node's CSINode |
| 1. Binding | claim Pending `WaitForFirstConsumer` until a pod; PV pinned to that pod's node; pod on the other node Pending on PV node affinity; two pods on one node shared RWO |
| 2. Modes and sizes | RWX on local-path `ProvisioningFailed`; 50 MiB in a 10Mi claim; RWOP second pod Pending; resize `Forbidden` without `allowVolumeExpansion` |
| 3. CSI path | Immediate claim bound with no pod; VolumeAttachment only with a pod; mount from `/var/lib/kubelet/pods/.../kubernetes.io~csi/.../mount`; kubelet volume stats for the CSI claim, none for the `hostPath` one; online resize: PV at once, claim 62 to 75 s later, no restart |
| 4. Snapshots | ready within 1 s (runs 4 and 5); restore = data at snapshot; clone = later data; smaller restore fails |
| 5. Reclaim | Delete: PV and directory gone in 2 to 3 s; Retain: Released, data kept, `FailedBinding` until `claimRef` removed |
| 6. Driver down | provisioning waits; attach timeout at 120 to 121 s; unmount "not found in the list of registered CSI drivers"; running pod kept its volume; recovery 9 to 17 s after the driver returned |
| 7. Node down | `Ready=Unknown` after 45 to 47 s; replacement `db-0` Pending on PV node affinity; back with data when the node returned |

Lessons kept in the script: the repository's `deploy/kubernetes-latest` is a symlink, which a Windows
checkout turns into a file holding the target name, so the script follows it; the hostpath driver keeps
volumes on its own node, so it must be pinned (in one unpinned run the pod on the old volume and the
deleted pod had not recovered after 300 s); the snapshot timer must stop when the snapshot is ready (an
earlier version timed the restores too); wait for a volume to detach before stopping the driver, or its
VolumeAttachment stays attached and the test takes another path.

Break it further: a claim on the driver's class from a pod on the other worker; deleting a claim in
use; `fsGroup` with many files; deleting the snapshot of a restored claim; a two-replica StatefulSet with
anti-affinity.

## Part C19: RBAC, ServiceAccounts and tokens

```bash
bash labs/05-kubernetes-internals/run-c19.sh
```

Files: `c19-kind.yaml` (control plane and one worker). Results (runs 10 and 11, each 7/7):

| Section | Measured |
|---|---|
| 0. Defaults | no token Secrets for eight ServiceAccounts; a new one: self-reviews, cluster trust bundles, discovery, health, OIDC discovery and JWKS; the default bindings for broad groups; `--token` with the admin kubeconfig authenticated as `kubernetes-admin` |
| 1. Evaluation | hand evaluation, `can-i`, `can-i --as` and real requests agree; the 403 names user, verb, resource, group, namespace |
| 2. Aggregation | an aggregate with no rules filled from a labelled ClusterRole; `aggregate-to-view` added a CRD to `view` |
| 3. Escalation | escalate, bind, create pods + `pods/log`, `serviceaccounts/token`, impersonate, `*` on roles: each refused, then allowed by one rule (`*` could not bind ClusterRole `admin`); `edit`'s Secrets and impersonate rules; `ConstrainedImpersonation` beta enabled |
| 4. Projected token | 3607 s requested, issued for a year with `warnafter` 3607 s; bound to pod and node; rejected 6 to 7 s after the pod object was gone; `automountServiceAccountToken: false` removed it |
| 5. TokenRequest and legacy | 10 minutes minimum; other audience rejected; a legacy Secret token without `exp`, labelled `legacy-token-last-used`, rejected 8 s after its Secret was deleted when just used and at once when idle; Secret-bound and deleted-ServiceAccount tokens rejected after 10 to 11 s |
| 6. Workload identity token | audience `sts.amazonaws.com`, 86,400 s, `kid` in the JWKS; the API server rejected it |

Lessons kept in the script: `kubectl --token` with a kubeconfig that holds a client certificate
authenticates with the certificate, so the script uses an empty kubeconfig; a container that prints a
token without a trailing newline leaves a partial log line that `kubectl logs` did not show, so the pod
echoes a newline; new RBAC rules can take a moment to apply, so the script retries; never pipe a command into `grep -q` under `pipefail` (grep exits early, the command dies of SIGPIPE, and the test fails).

Break it further: `create deployments` instead of pods; `edit` and RoleBindings; a binding to a whole
ServiceAccount group; reusing a token after its pod moved; a dangerous `aggregate-to-view` label.

## Part C20: pod security and Secrets

```bash
bash labs/05-kubernetes-internals/run-c20.sh
```

Files: `c20-kind.yaml` (control plane and one worker). Results (runs 2 to 11; the review fixes added checks from run 4; runs 10 and 11 passed 5/5):

| Section | Measured |
|---|---|
| 1. Pod Security Admission | baseline rejected privileged and hostPath pods; warn=restricted warned; restricted rejected a plain pod and admitted a hardened one; relabelling warned about a running violator; `--dry-run=server` listed violators; `runAsNonRoot` with a root image `CreateContainerConfigError`; a Deployment's pods `FailedCreate` |
| 2. Privileged pod | node hostname and processes; 7 of 8 token files readable through the mount (the eighth, 0600 uid 1000, after `nsenter`); another namespace's token read its Secret; kubelet certificate `system:node:c20-worker`; `crictl exec` into the victim after `nsenter`; a file written onto the node |
| 3. Secrets in etcd | base64 in the API; password in clear text in etcd |
| 4. Encryption at rest | API server back after 37 to 45 s; new Secret `k8s:enc:aescbc:v1:key1:`; 3 of 4 Secrets without the prefix before the rewrite, 0 after (4 replaced, 0 errors) |
| 5. Updates | volume v2 after 66 to 86 s (seven runs); env and `subPath` stayed v1; immutable Secret refused the change; Secret volume on tmpfs; a 1,100,000-byte Secret refused |

Lessons kept in the script: etcd values are binary after the prefix, so compare exactly the prefix's
length, and count encrypted Secrets key by key (a `grep` over all values cannot work on binary data);
`crictl exec` from a pod needs `nsenter` into the node's network namespace (its streaming port is on the
node's loopback); the first waiting reason of a new container is `ContainerCreating`, so wait for the
real error; `kubectl apply` on a Secret made with `create` warns about a missing annotation, so the update
uses `replace`.

Break it further: a pinned older `enforce-version`; `hostPID` alone; removing `identity` before the
rewrite; losing the key file; `defaultMode: 0400` with a non-root user.

## Part C23: a kubeadm upgrade, v1.36.4 to v1.37.0

```bash
bash labs/05-kubernetes-internals/run-c23.sh
```

Files: `c23-kind.yaml` (control plane and two workers, all `kindest/node:v1.36.4`). Results (runs 2 to 8; runs 5 to 8 passed 6/6):

| Section | Measured |
|---|---|
| 1. Workload | 4 web pods, 2 per worker; PDB `minAvailable: 3`; two clients outside the cluster, one to the control plane's NodePort and one to a worker's, every 0.2 s |
| 2. APIs | `Warning: v1 Endpoints is deprecated in v1.33+`; the metric's endpoints series; `policy/v1beta1` PDB: `no matches for kind` |
| 3. Control plane | plan: etcd 3.6.8 to 3.7.0, control plane, CoreDNS, kube-proxy; apply 171 to 195 s; kubeadm's log order (certificates, etcd, API server, controllers, kubelet config, add-ons); `/readyz` failing for 105 to 119 s; backups in `/etc/kubernetes/tmp`; kubelets still v1.36.4; control plane drained and its kubelet replaced in 23 to 29 s |
| 4. Drain blockers | DaemonSet, emptyDir and unmanaged pods refused without flags; PDB 4 of 4: 10 refused evictions and no web pod evicted, `global timeout reached: 25s`, node left cordoned |
| 5. Workers | each drained with web never below 3 available, `kubeadm upgrade node`, new kubelet, uncordoned in 11 to 26 s; all four web pods ended on one worker |
| 6. Downgrade and traffic | kubeadm v1.37.0: "can only be used to upgrade to Kubernetes version 1.37"; the old kubeadm failed CoreDNS preflight checks (both dry runs); both clients got only 200s |

Lessons kept in the script: in a kind node `/tmp` is a tmpfs, so `docker cp` into it writes under the
mount where nothing sees it; a topology spread constraint counts the tainted control-plane node unless
`nodeTaintsPolicy: Honor`; read add-on versions from the DaemonSet and Deployment specs, not from pods,
right after an upgrade; drain the control-plane node before replacing its kubelet, so the traffic
client runs outside the cluster.

Break it further: skipping a minor; a worker three or four minors back; a single-replica PDB; losing the
client's target node; restoring kubeadm's manifest backup after etcd 3.7.

## Part C26: etcd snapshot, restore, and rebuild

```bash
bash labs/05-kubernetes-internals/run-c26.sh
```

Files: `c26-kind.yaml` (control plane and one worker); the script writes its "Git" manifest into its
work directory. Results (runs 4 to 7, the current script; runs 6 and 7 passed 3/3):

| Section | Measured |
|---|---|
| 1. Snapshot | `etcdctl snapshot save` of 1.40 to 1.54 MB (423 to 432 keys) in 337 to 404 ms with exec overhead; the PKI (22 files) copied separately |
| 2. Disaster | changes after the snapshot, then namespace `app` deleted in 13 s, its PV and directory gone; an unbound token rejected with its ServiceAccount |
| 3. Restore | `/readyz` failing from 1 to 2 s until 34 to 35 s (static pods stopped after 31 s); namespace, 2 replicas, `mode=v1` and the hand-made Secret back; later objects gone; PVC bound, an empty `DirectoryOrCreate` directory; pods with identical UIDs (restartCount 1); resourceVersion about 10^9 + snapshot revision; ServiceAccount UID unchanged, its dead token accepted again, the Secret-bound one rejected |
| 4. Rebuild | a second cluster and the manifests in 41 to 43 s; empty volume; web pods `CreateContainerConfigError` (Secret not in Git); old token and admin certificate rejected; different CA |

Lessons kept in the script: the etcd image has no shell, so etcdctl and etcdutl run directly through
`crictl exec`; the restore must reuse the member's `--name` and peer URLs from the etcd manifest; read
a restored pod's volume only after the pod is reachable again; assign variables before `{ ...; } | tee`
blocks (a subshell), not inside them.

Break it further: restore without `--bump-revision`; restore without the PKI; an encrypted snapshot
without its key; recover one Deployment without rewinding; a snapshot of 10,000 ConfigMaps.

## Teardown

Nothing to do: the scripts delete their kind clusters (unless `KEEP_CLUSTER=1`; then
`kind delete cluster --name c4`, `c5`, `c6`, `c7`, `c9`, `c18`, `c19`, `c20`, `c23`, `c26` or `c26b`) and the etcd containers, volumes and network.

## What you should now be able to explain

- Which step of the request path produces 401, 403, 422, 409, 410 and 429.
- Why mutating admission runs before validating admission, and how to prove what a mutation did.
- How an informer resumes a watch, and when it has to relist.
- How APF decides which requests to reject, and why one client's 429s do not affect another's.
- What etcd does when it loses its leader and when it loses quorum.
- Why etcd's database stays large after deletes, and the recovery from a space-quota alarm.
- Why a pod is Pending, from its FailedScheduling message, and why spread constraints never rebalance.
- How preemption chooses victims, and why a PodDisruptionBudget did not stop it.
- How each request and limit becomes a cgroup file, and why a container is throttled at a low average.
- Why a controller that missed events still converges, and how a Deployment becomes pods.
- What each deletion propagation policy does, and why finalizers leave objects and namespaces stuck.
- How a claim becomes a mounted volume, and why a pod with a volume is Pending or stuck in ContainerCreating.
- Which RBAC permissions escalate, and what a pod's token contains and when it stops working.
- What Pod Security levels allow, what a privileged pod reaches, and how Secrets are stored and updated.
- How a cluster is upgraded one minor at a time, what users notice, and what blocks a drain.
- What an etcd snapshot restores and what it does not, and when to rebuild instead.

## Part C24: quotas, priority classes and a virtual cluster (`run-c24.sh`)

**Status: tested.** Runs 4 and 5 passed on fresh clusters on 2026-12-02 (runs 1 to 3 exposed lab bugs, fixed).

```bash
bash labs/05-kubernetes-internals/run-c24.sh   # about 8 minutes; KEEP=1 keeps c24 and c24-limited
```

Cluster `c24` (default API server): a tenant namespace with a ResourceQuota and LimitRange (`c24/tenants.yaml`),
and which PriorityClasses a tenant pod may use. Cluster `c24-limited` (`c24/kind-limited.yaml`): the API server
reads `c24/admission.yaml`, which admits `platform-critical` pods only in namespaces with a matching quota. Then
a vcluster (chart 0.38.0) for tenant `team-b` on `c24`, reached with the `kubectl` inside the kind node through
the virtual API server's Service IP (port-forwards from Windows proved unreliable).

## Part C25: scale with KWOK fake nodes and pods (`run-c25.sh`)

**Status: tested.** Runs 7 to 9 passed on fresh clusters on 2026-12-02 and 2026-12-03 (runs 1 to 6 exposed lab bugs, each fixed; run 9 is the final script).

```bash
bash labs/05-kubernetes-internals/run-c25.sh   # about 12 minutes; KEEP=1 keeps c25
```

KWOK v0.8.0 (`kwok.yaml` and `stage-fast.yaml`, downloaded to `out/kwok/`) on kind cluster `c25`: 500 fake nodes,
then a Deployment scaled from 0 to 3,000 pods with the controller manager's default client limits and again after
the script adds `--kube-api-qps=200 --kube-api-burst=400` to its static pod manifest inside the node. Then LIST
timings, and one Service over 3,000 pods. etcd figures come from `etcdctl endpoint status` in the etcd pod,
memory from `crictl stats` on the node. Only the control plane is real: no kubelets, containers or networking.
