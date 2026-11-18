# Lab: Kubernetes internals

**Status: tested.** Part C4 (`run-c4.sh`, 8 checks) ran end to end on 2026-11-18 with every check passing
(kind with `kindest/node:v1.37.0` on Docker Desktop 29.9.3; curl and kubectl on the host, curl and jq
inside the node). Parts for C5 (etcd) and later chapters are added with those chapters.
**Time:** about 3 minutes to run, 40 minutes to read and try the break-it exercises.
**Teaches:** C4.

## Prerequisites

Docker, `kind`, `kubectl` and `curl`. The script creates the kind cluster `c4` (pulling
`kindest/node:v1.37.0` if needed) with an audit policy mounted from `out/audit/`, and deletes the
cluster at the end; set `KEEP_CLUSTER=1` to keep it.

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

## Teardown

Nothing to do: the script deletes its kind cluster (unless `KEEP_CLUSTER=1`; then
`kind delete cluster --name c4`).

## What you should now be able to explain

- Which step of the request path produces 401, 403, 422, 409, 410 and 429.
- Why mutating admission runs before validating admission, and how to prove what a mutation did.
- How an informer resumes a watch, and when it has to relist.
- How APF decides which requests to reject, and why one client's 429s do not affect another's.
