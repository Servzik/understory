# Part K cheat sheet: system design

Sections are added as each Part K chapter is written. Written so far: K0 to K12 (Part K complete).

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

## K3 CI/CD platform

**The 60-second version.** Size runners from offered load (jobs a minute x minutes per job) at the peak, with margin
below full utilisation. Ephemeral runners in pools by trust and size, autoscaled with a scheduled warm pool, remote
caches with complete keys, OIDC credentials, signed artefacts promoted by digest, GitOps delivery. Watch queue time.

| | |
|---|---|
| SD-07 load | 12,000 jobs a day, 8 min each, peak 20/min: 162 erlangs (67 average) |
| Static (simulated) | 77: median wait 255 min · 175 (Erlang C): worst-day p95 2.7 min · 190: never queued, 34% busy |
| Autoscale (simulated) | from zero: every job +2 min, half the runner-hours · warm 50 in 08-18: 93% start at once, +7% |
| ARC | target = minRunners + assigned jobs, cap maxRunners; no schedule (cron) |
| Trust | ephemeral, pools by trust, OIDC, SHA pins, env vars for untrusted text, signed digests |

## K4 Observability platform

**The 60-second version.** Size by active series. Scrape and alert locally per cluster with per-scrape limits;
remote-write to a replicated, multi-tenant store with per-tenant limits; meta-monitor from outside. A limit refuses a
team's whole scrape; remote write survives store outages up to about 2 hours.

| | |
|---|---|
| SD-10 | 20 M series, 1.33 M samples/s, 2.6 TB / 15 days; one head 30-41 GB |
| Mimir ratios | ingester 1 core, 2.5 GB, 5 GB disk per 300 k series x RF 3; distributor 1 core + 1 GB per 25 k samples/s |
| sample_limit (measured) | over it: whole scrape refused (`up` 0); no limit: +20,000 series in server and store |
| Remote write (measured) | 60-s outage: no gap, 0 failed, caught up in 4-7 s; loss after ~2 h (WAL compaction) |

## K5 Secure supply chain

**The 60-second version.** Ephemeral CI with OIDC; per build an SBOM, a scan, a keyless signature and provenance,
pushed by digest; GitOps promotes digests; admission verifies signer and source and requires digests. Store and index
SBOMs; search every name; block bad digests only where pods name digests.

| | |
|---|---|
| SLSA | L1 provenance · L2 signed, hosted (after-build tampering) · L3 hardened (during build) |
| SBOM (measured) | 3-11 s per image; 0.2 s to search six; zlib1g vs zlib; Go modules in binaries |
| Admission (measured) | digest denylist admitted the same image by tag; require digests closes it |
| Default | allowlist of CI-signed digests; denylist for incidents; init and ephemeral containers too |

## K6 GPU cloud (P2 depth)

**The 60-second version.** Pool GPUs behind Kueue: per-team quotas in a cohort, borrowing, preemption only of borrowed
quota with checkpoints, all-or-nothing for gangs, packing placement, separate pools for small work (MIG or
time-slicing) and for serving.

| | |
|---|---|
| GPUs | whole units in limits; time-slicing (no isolation) vs MIG (isolated) |
| Gang (computed) | two 96-GPU jobs pod by pod: 8 of 12 pods each, 128 GPUs held, no progress |
| Quotas (simulated) | strict p95 10.9 h · borrow 0.52 h · preempt 0.19 h, 141 / 355 GPU-h lost a week (30-min / no ckpts) |
| Placement (simulated) | spread small jobs: 16+ GPU p95 3.1 -> 17.2 h |

## K7 Zero-downtime migration

**The 60-second version.** Expand, migrate, contract in reversible steps. Major upgrades by logical replication and a
seconds-long cutover (sequences, DDL freeze). Backfills batched, committed, throttled on replica lag. Platform moves by
weighted traffic, service by service.

| | |
|---|---|
| One UPDATE (measured) | writers wait up to 3.4 s; replica 375-385 MB behind |
| Batches (measured) | writers p99 14-18 ms; replica still 371-379 MB behind |
| Throttled at 4 MB (measured) | replica 16.5-17.2 MB; 4x longer |
| Upgrade | replicate, freeze DDL, pause, catch up, setval, switch, keep old |

## K8 Global load balancing

**The 60-second version.** Steer with a global entry (fast for new connections) or DNS (after caches); balance per
request at L7 in each Region; bound connection lifetime with jitter so scale-outs, dials and drains take effect; size
each Region for a neighbour's load.

| | |
|---|---|
| Measured (HAProxy, 8 keep-alive clients) | scale-out 2 -> 4: L4 0% to new · L4 + 5-s max age 49-50% · L7 50% at once |
| Dials | new connections only (Global Accelerator docs) |
| DNS failover | detection + caches (D7: 18-19 s at TTL 20) |
| Capacity | 4 Regions x 3 zones: 2x load |

## K9 Rate limiter and API gateway

**The 60-second version.** A limit is a counter; where it lives decides what gets through. Two stages: local token
bucket, then a shared counter sharded by customer with a short timeout and a circuit breaker; fail open or closed per
endpoint; 429 with Retry-After; thin gateway.

| | |
|---|---|
| Measured (limit 100, offered 200, 3 replicas) | local full 200/s · split 100/s even, 33/s pinned · shared 100/s |
| Counter down (measured) | fail open 200/s, +50 ms per request · fail closed 0/s |
| Trap (measured) | a timeout that does not cover DNS resolution hung for seconds |

## K10 Incident-response and on-call system

**The 60-second version.** Symptoms (burn-rate) -> Alertmanager cluster (every Prometheus sends to every member) ->
paging with escalation and a second channel -> roles -> blameless postmortems with tracked actions; a dead man's
switch watched from outside.

| | |
|---|---|
| HA (measured, 60 s, 10-s repeat) | clustered + send to all: 4, then 4 from the survivor · unclustered: 10-12 · send to one: 4, then 0 |
| Dead stack | external watcher on an always-firing alert (G10: ~4 min until Alertmanager notices) |
| Health | pages per shift, out-of-hours, acknowledgement time, actionable share |

## K11 Reliable distributed training

**The 60-second version.** Failure is routine at scale, so make each one cheap: notice, replace, restore, repeat little.

| | |
|---|---|
| Rate | one per node every 6,335 h (Llama 3 paper); 1,024 nodes: every 6.2 h |
| Interval | sqrt(2 x save x time between failures) = 27 min |
| Useful (simulated) | 99.1% / 97.1% / 90.3% at 128 / 1,024 / 8,192 GPUs |
| Levers | 5 s save +4.9 points · no spares -12 · 4 h interval -21 |

## K12 Fine-tuning API platform

**The 60-second version.** One frozen base per pool, many small adapters, fair turns per tenant, idempotent submission, failures with a cause,
customer code kept outside.

| | |
|---|---|
| Sharing (simulated) | 1 tenant 4% busy · 8: 48% · 8 sending early: 90% |
| Greedy tenant | first come: p95 87.9 s · turns: 7.9 s |
| Retry safety | idempotency key in the job's transaction; numbered steps |
| Scale on | waiting time, not use |
