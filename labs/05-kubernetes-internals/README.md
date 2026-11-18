# Lab: Kubernetes internals

**Status: tested.** Part C4 (`run-c4.sh`, 8 checks) ran end to end on 2026-11-18 with every check passing
(kind with `kindest/node:v1.37.0` on Docker Desktop 29.9.3; curl and kubectl on the host, curl and jq
inside the node). Part C5 (`run-c5.sh`, 9 checks) ran end to end on 2026-11-18 with every check
passing (etcd 3.6.16 from `quay.io/coreos/etcd`, a Debian client image with the same release's
etcdctl and etcdutl, and a kind cluster whose etcd is 3.7.0). Later chapters add their own parts.
**Time:** about 3 minutes (C4) and 4 minutes (C5) to run, 40 minutes each to read and try the
break-it exercises.
**Teaches:** C4, C5.

## Prerequisites

Docker, `kind`, `kubectl` and `curl`. The C4 script creates the kind cluster `c4` (pulling
`kindest/node:v1.37.0` if needed) with an audit policy mounted from `out/audit/`; the C5 script pulls
`quay.io/coreos/etcd:v3.6.16`, builds a client image, runs etcd containers on the Docker network
`c5net` and creates the kind cluster `c5`. Both delete what they created at the end; set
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

## Teardown

Nothing to do: the scripts delete their kind clusters (unless `KEEP_CLUSTER=1`; then
`kind delete cluster --name c4` or `--name c5`) and the etcd containers, volumes and network.

## What you should now be able to explain

- Which step of the request path produces 401, 403, 422, 409, 410 and 429.
- Why mutating admission runs before validating admission, and how to prove what a mutation did.
- How an informer resumes a watch, and when it has to relist.
- How APF decides which requests to reject, and why one client's 429s do not affect another's.
- What etcd does when it loses its leader and when it loses quorum.
- Why etcd's database stays large after deletes, and the recovery from a space-quota alarm.
