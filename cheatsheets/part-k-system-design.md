# Part K cheat sheet: system design

Sections are added as each Part K chapter is written. Written so far: K0 to K2.

## K0 Method and scoring rubric

**The 60-second version.** Restate, agree the top three requirements and SLOs, then only the numbers that change a
decision. A simple working design, scaled step by step (NALSD: possible, better, feasible, resilient). Deep dives on
the crux, chosen by you, each with a decision. Failure analysis by domain. Finish with rollout, observability and
cost. Scored on navigation, design, depth and communication, not on final numbers.

| | |
|---|---|
| 45 minutes | clarify 5 · numbers 5 · interface 5 · high level 12 · deep dives 10 · failures 5 · operations 3 |
| Numbers | only when they decide; assumptions aloud; powers of ten; peak; every binding resource |
| Conversions | 86,400 s a day; 1M a day is about 12/s; 1 KB x 1B = 1 TB |
| Sizing | cores = rate x CPU s / utilisation; servers x N/(N-1) for zones; in flight = rate x latency |
| Failure domains | process, node, zone, Region, dependency, bad change, overload, control plane |
| Staff | crux early, cut complexity, decide, depth from experience, operating the system |
| NALSD figures | 86.4 TB/day; 2,500 disks; 1,563 machines (reproduced) |

## K1 Multi-tenant Kubernetes platform

**The 60-second version.** Namespaces in shared clusters per Region and environment for semi-trusted teams; a bundle
from Git per team (RoleBinding to the group, quota, LimitRange, default-deny NetworkPolicies with DNS, Pod Security
restricted), guarded by an admission policy because `admin` can delete the namespace's NetworkPolicies. Size does not
force more clusters; isolation and blast radius do. Upgrades in waves.

| | |
|---|---|
| Models | namespace · + node pools · + sandbox · virtual control plane · cluster per tenant |
| admin role (measured) | no: quota, LimitRange, namespace labels; yes: NetworkPolicy delete, RoleBindings |
| Quota (measured) | Deployment accepted, 5 of 8 pods, `FailedCreate` on the ReplicaSet |
| Not isolated | API server, etcd, DNS names, cluster-scoped objects, nodes |
| Limits (1.37) | 110 pods/node, 5,000 nodes, 150,000 pods |
| SD-01 | 9,000 pods, 264 nodes with zone headroom |

## K2 Multi-region active-active

**The 60-second version.** Serve from every Region; give each customer's writes a home Region; replicate
asynchronously for reads and DR; re-home by an operator-started runbook on Region loss. Multi-writer without
coordination diverges or loses writes; idempotency keys only work where the key is stored. Two Regions of three
zones need 3x the load.

| | |
|---|---|
| Measured (PostgreSQL 18) | same row both sides: swapped, `update_origin_differs`; retry under lag: two charges, `insert_exists` stopped replication |
| Fixes | home Region per key; pass idempotency keys to the provider; events instead of overwrites; synchronous where needed |
| Capacity | R/(R-1) x Z/(Z-1): 2x3 = 3.0, 3x3 = 2.25 |
| Sync writes | 30 ms RTT: 32/s per key; 80 ms: 12/s |
| Failover | detect, decide (person), runbook (data plane), DNS caches; fence the old Region |
