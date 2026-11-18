# Lab: Kubernetes internals

**Status: tested.** Part C4 (`run-c4.sh`, 8 checks) ran end to end on 2026-11-18 with every check passing
(kind with `kindest/node:v1.37.0` on Docker Desktop 29.9.3; curl and kubectl on the host, curl and jq
inside the node). Part C5 (`run-c5.sh`, 9 checks) ran end to end on 2026-11-18 with every check
passing (etcd 3.6.16 from `quay.io/coreos/etcd`, a Debian client image with the same release's
etcdctl and etcdutl, and a kind cluster whose etcd is 3.7.0). Part C6 (`run-c6.sh`, 8 checks) passed
on its first run on 2026-11-18 (a four-node kind cluster) and again after review fixes that added a
plain-rollout comparison and tighter assertions. Part C7 (`run-c7.sh`, 9 checks) passed every check
on its third run on 2026-11-18, after fixes to the script's own checks, and again on a fourth run after review fixes (one-node kind cluster, a controller in `python:3.13-alpine`). Later
chapters add their own parts.
**Time:** about 3 (C4), 4 (C5), 5 (C6) and 5 (C7) minutes to run, 40 minutes each to read and try the break-it
exercises.
**Teaches:** C4, C5, C6, C7.

## Prerequisites

Docker, `kind`, `kubectl` and `curl`. The C4 script creates the kind cluster `c4` (pulling
`kindest/node:v1.37.0` if needed) with an audit policy mounted from `out/audit/`; the C5 script pulls
`quay.io/coreos/etcd:v3.6.16`, builds a client image, runs etcd containers on the Docker network
`c5net` and creates the kind cluster `c5`; the C6 script creates the four-node cluster `c6`; the C7 script creates `c7` and runs a small Python controller in it. All delete what they created at the end; set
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

## Teardown

Nothing to do: the scripts delete their kind clusters (unless `KEEP_CLUSTER=1`; then
`kind delete cluster --name c4`, `c5`, `c6` or `c7`) and the etcd containers, volumes and network.

## What you should now be able to explain

- Which step of the request path produces 401, 403, 422, 409, 410 and 429.
- Why mutating admission runs before validating admission, and how to prove what a mutation did.
- How an informer resumes a watch, and when it has to relist.
- How APF decides which requests to reject, and why one client's 429s do not affect another's.
- What etcd does when it loses its leader and when it loses quorum.
- Why etcd's database stays large after deletes, and the recovery from a space-quota alarm.
- Why a pod is Pending, from its FailedScheduling message, and why spread constraints never rebalance.
- How preemption chooses victims, and why a PodDisruptionBudget did not stop it.
- Why a controller that missed events still converges, and how a Deployment becomes pods.
- What each deletion propagation policy does, and why finalizers leave objects and namespaces stuck.
