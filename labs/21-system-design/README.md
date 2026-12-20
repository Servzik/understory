# Lab 21: system design

**Status: tested.** `run-k0.sh` (3 checks) passed 3/3 on 2026-12-02 (Python 3 from the repository `.venv`, Git Bash).
**Time:** seconds. No Docker.

```bash
bash labs/21-system-design/run-k0.sh
python3 labs/21-system-design/estimate.py rate 2e8 3                 # 200 million a day, peak 3x average
python3 labs/21-system-design/estimate.py servers 7000 0.05 8 0.6 3  # peak rate, CPU s, cores, utilisation, zones
```

`estimate.py` is a back-of-the-envelope helper for Part K: rates from daily counts, storage, servers at a target
utilisation and with a zone's worth of spare capacity, Little's law, bandwidth, and device counts. Units are decimal.
Every result is **computed**, not measured. `run-k0.sh` checks the helper against arithmetic published elsewhere, so
that later chapters can use it:

| Section | Compared with | Result |
|---|---|---|
| 1. NALSD | Google SRE workbook, chapter 12: 86.4 TB a day, 2,500 disks, 1,563 machines | all three reproduced |
| 2. A18 | the handbook's worked example: about 2,300 a second, 350 cores, about 73 servers, about 110 to lose a zone, 700 in flight | reproduced; per-zone rounding gives 111 |
| 3. D10 | a load of 4 instances across 3 AZs: 6 | reproduced |

### Break it

1. Switch the helper to binary units and rerun section 1.
2. Size A18's example for four zones.
3. Give NALSD's machines 256 GB of RAM.

### What you should now be able to explain

- How to turn a daily count into a peak rate, and a peak rate into servers with a failure margin.
- Why NALSD's single machine fails on IOPS and RAM before the design is distributed.

## K1: a tenant bundle tested from the tenants' side (`run-k1.sh`, runs 4 and 5)

**Status: tested.** `run-k1.sh` (6 checks) passed 6/6 on runs 3, 4 and 5 on 2026-12-02 (kind v0.33.0, Kubernetes
1.37.0 with kindnet, busybox 1.37). Runs 1 and 2 failed on the script's own assumptions (see below). **Time:** about
3 minutes. Needs Docker, kind and kubectl.

```bash
bash labs/21-system-design/run-k1.sh
KEEP_CLUSTER=1 bash labs/21-system-design/run-k1.sh   # keep the cluster kind-k1
```

A two-node kind cluster `k1` (`k1/kind.yaml`). Namespaces `team-a` and `team-b` get the same bundle
(`k1/tenant.yaml`). The script impersonates `alice` (group `team-a`) and `bob` (group `team-b`). Section 5 adds the
namespace `outside` (no bundle) and the ValidatingAdmissionPolicy in `k1/guard.yaml`. The cluster is deleted at the
end.

| Section | What it does | Measured (runs 4 and 5) |
|---|---|---|
| 1. RBAC | `auth can-i` as the tenant with `admin` bound in its namespace | no: other namespace, own quota, LimitRange, namespace labels; yes: delete NetworkPolicies, create RoleBindings |
| 2. Quota | 8 replicas against `pods: 5`; a 2-CPU limit; a LoadBalancer Service | apply succeeded, 5/8 ready, `FailedCreate` "exceeded quota"; LimitRange defaults 100m/64Mi; both refused |
| 3. Pod Security | a privileged pod; relabelling the namespace | refused; forbidden |
| 4. Network | same namespace, across tenants, DNS | answered; timed out both ways; other tenant's Service resolved |
| 5. Guard | tenant deletes its NetworkPolicies, then with the admission policy | an un-onboarded pod reached the tenant; with the policy the deletes were refused, the admin allowed, and the pod blocked again |
| 6. Computed | SD-01 sizing with `estimate.py` | 9,000 pods, 264 nodes with zone headroom, far below documented limits |

### Break it

1. Remove the LimitRange and apply the same Deployment.
2. Bind `edit` instead of `admin`, and rerun section 1.
3. Remove `allow-dns` and watch the client.
4. Change the guard to `validationActions: [Warn]`.

### What the earlier runs taught (K1)

- **Run 1** assumed `admin` could delete the LimitRange; it cannot (the check now expects "no"). A `can-i patch
  namespace team-a` printed nothing; `namespaces/team-a` is the form that works. The client pod in `team-a` was
  refused because terminating pods still counted against the pod quota; the script now waits for them. The guard
  test used `team-b` as the intruder, but `team-b`'s own egress policy blocked it whatever `team-a` did, so a
  namespace without the bundle now plays that part.
- **Run 2** reran the unpatched script (the patch had not applied). Runs 3 to 5 are of the final version.

## K2: writes in two Regions (`run-k2.sh`, runs 2 and 3)

**Status: tested.** `run-k2.sh` (5 checks) passed 5/5 on runs 1, 2 and 3 on 2026-12-02 (PostgreSQL 18.7). **Time:**
about 1 minute. Needs Docker, bash and Python 3.

```bash
bash labs/21-system-design/run-k2.sh
```

Two PostgreSQL 18.7 containers, `k2-east` and `k2-west`, on the internal network `k2-net`, each publishing `accounts`
and `payments` and subscribing to the other with `origin = none` (`wal_level=logical`, `track_commit_timestamp=on`).
Lag is made by disabling a subscription. Server logs go to `out/k2-DATE-TIME/`. No host ports; containers and network
are removed at the end.

| Section | What it does | Measured (runs 2 and 3) |
|---|---|---|
| 0. Setup | rows written on each side | crossed in 0.44-0.70 s (one machine: apply delay); no loop |
| 1. Same row | both sides update account 1 while replication is paused | values swapped (east 200 west, west 100 east); `update_origin_differs` 1 on each |
| 2. Idempotency | retry of a payment in the other Region, caught up and lagging | caught up: `INSERT 0 0`; lagging: `INSERT 0 1`, two charges, `insert_exists` and apply errors on both, a later payment did not cross |
| 3. Home routing | both attempts sent to the key's home | `INSERT 0 1`, then `INSERT 0 0` |
| 4. Computed | capacity for Regions x zones; synchronous writes per key | 1.5, 3.0, 2.25, 2.0 x load; 500, 32, 12 writes/s at 1, 30, 80 ms |

### Break it

1. Turn `track_commit_timestamp` off and rerun section 1.
2. Resolve section 2 with `ALTER SUBSCRIPTION ... SKIP` and the LSN from the log.
3. Record events instead of updating a balance in section 1.

## K3: sizing a CI runner fleet (`run-k3.sh`, runs 2 and 3)

**Status: tested.** `run-k3.sh` (3 checks) passed 3/3 on runs 2 and 3 on 2026-12-02, with identical output (the
simulation is seeded). Everything is **simulated or computed**; nothing is measured on a real CI system. **Time:**
about 15 seconds. Python 3 only.

```bash
bash labs/21-system-design/run-k3.sh
python3 labs/21-system-design/k3sim.py day autoscale 30 2 1000 scheduled
```

`k3sim.py` is a discrete-event simulation of one FIFO queue served by runners. Its assumptions: 12,000 jobs a day,
an hourly working-day profile peaking at 20.2 a minute, exponential job times with a mean of 8 minutes, and a 2-minute
start for new autoscaled runners. Autoscaling follows ARC's documented `minRunners` rule. Each policy runs 20 seeded
days.

| Section | What it does | Result (runs 2 and 3) |
|---|---|---|
| 1. Validation | M/M/c, 10 runners, 8 erlangs, 300,000 jobs | P(wait) 0.404 against Erlang C 0.409; mean wait 1.58 against 1.64 min |
| 2. Static | 77 (average), 175 (Erlang C at peak), 190 runners | median wait 255 min; worst-day p95 2.66 min; never queued, 34% busy |
| 3. Autoscale | from zero; warm pool 50 in 08-18; warm pool 50 all day | every job waits 2 min, 1,998 runner-hours; 6.8% of working-hour jobs wait, 2,140; 6%, 2,815 |

### Break it

1. A 5-minute start time.
2. `maxRunners` 150.
3. Fixed 8-minute jobs instead of exponential.

### What the earlier runs taught (K3)

- **Before run 1** the Erlang C function overflowed for pools over about 170 (factorials); it now uses the Erlang B
  recursion. A single simulated day showed one bad hour for the 175-runner pool, so every policy now runs 20 seeded
  days and reports the typical and the worst day. A claim that the warm pool's waiting jobs were all outside its hours
  was checked and found partly wrong (6.8% of working-hour jobs waited too); the simulator now prints the split.
  **Run 1** passed 3 of 3 before that split was added.

## K4: a metrics platform's guardrails and remote write (`run-k4.sh`, runs 2 and 3)

**Status: tested.** `run-k4.sh` (3 checks) passed 3/3 on runs 2, 3 and 4 on 2026-12-02 (Prometheus 3.16.0).
**Time:** about 3 minutes. Needs Docker, bash and Python 3.

```bash
bash labs/21-system-design/run-k4.sh
```

On the internal network `k4-net`: exporters `k4-a` and `k4-b` (`k4/exporter.py` in netshoot), the sender `k4-prom`
(`k4/prometheus.yml`: jobs `team-a` and `team-b` with `sample_limit: 1000`, `team-b-nolimit` without), the receiver
`k4-recv` (`--web.enable-remote-write-receiver`) and a client. No host ports; everything is removed at the end. The
list of remote-write metrics the sender exposes is saved to `out/k4-rw-metrics.txt`.

| Section | What it does | Measured (runs 2 and 3) |
|---|---|---|
| 1. Remote write | receiver stopped for 60 s | lag 68-69 s at the end, pending capped at 13,434-13,639, 0 failed, caught up in 4.1-6.7 s, no gap |
| 2. Cardinality | team-b's exporter 200 -> 20,000 series | team-b `up` 0 (limit), team-b-nolimit added 20,000 (head 615 -> 21,215), team-a unaffected |
| 3. Computed | SD-10 sizing | 1.33 M samples/s, 2.6 TB / 15 days, 30-41 GB head, Mimir ratios |

### What the earlier runs taught (K4)

- **Run 1** read the sender's remote-write lag and head series by querying the sender's own TSDB, which does not
  scrape itself, so every reading was "none" and the catch-up loop ran to its limit (a false 238 s). The script now
  reads the sender's `/metrics` directly. **Run 1 again** failed only because the first window checked started
  before the receiver had 20 s of data; the script now waits 30 s before the outage.

## K5: a compromised dependency, found and blocked (`run-k5.sh`, runs 2 and 3)

**Status: tested.** `run-k5.sh` (3 checks) passed 3/3 on runs 2, 3 and 4 on 2026-12-02 (Syft 1.55.0, kind v0.33.0,
Kubernetes 1.37.0). **Time:** about 3 minutes. Needs Docker, kind, kubectl, syft and Python 3; uses local images.

```bash
bash labs/21-system-design/run-k5.sh
```

SBOMs (`syft docker:IMAGE -o syft-json`) for busybox 1.37, postgres 18.7, haproxy 3.2.9, Prometheus 3.16.0, netshoot
v0.9 and Loki 3.7.10 go to `out/k5-DATE-TIME/sbom/`; `k5sbom.py` searches them. A kind cluster `k5` is created for
section 3 and deleted at the end (`KEEP_CLUSTER=1` keeps it); policies are bound only to the namespace `k5`.

| Section | What it does | Measured (runs 2 and 3) |
|---|---|---|
| 1. SBOMs | six images | 1 to 470 packages, 2.6-11.3 s each |
| 2. Search | zlib by one name and by all; controls with dpkg-query and apk; golang.org/x/net | 2 images by `zlib1g`, 3 by any name, versions matched; the Go module in 3 images' binaries |
| 3. Admission | digest denylist, then require digests, with `--dry-run=server` | digest denied, same image by tag admitted; then the tag denied, another digest admitted |

### What the earlier runs taught (K5)

- **Run 1**: the Alpine control `apk info -v zlib` printed the package description, not its version; `apk info -v`
  (all installed packages) with a filter gives the version. Section 2 failed only on that control.

## K6: scheduling a shared GPU cluster (`run-k6.sh`, runs 2 and 3)

**Status: tested.** `run-k6.sh` (5 checks) passed 5/5 on runs 2 and 3 on 2026-12-02, with identical output (seeded).
Everything is **simulated or computed**; no GPU is involved. **Time:** about 20 seconds. Python 3 only.

```bash
bash labs/21-system-design/run-k6.sh
```

`k6sim.py` simulates 16 nodes of 8 GPUs and four teams with 32 GPUs of nominal quota each, bursty demand at 75% on
average, jobs of 1 to 32 GPUs lasting 2 hours on average, best-effort FIFO. It is checked against Erlang C first.

| Section | What it does | Result (runs 2 and 3) |
|---|---|---|
| 1. Validation | one team, 1-GPU jobs, quota 32, 90% busy, 30,000 h | P(wait) 0.449 against 0.458; mean wait 0.277 against 0.286 h |
| 2. Gangs | two 96-GPU jobs, pod by pod against all-or-nothing | 8 of 12 pods each, 128 GPUs held; then one runs, one waits |
| 3. Quotas | strict, borrowing, borrowing with preemption (30-min checkpoints) | p95 10.9 h, 0.52 h, 0.19 h; 141 GPU-hours lost a week |
| 4. Checkpoints | preemption without them | 355 GPU-hours lost a week |
| 5. Placement | packing against spreading small jobs | 16+ GPU jobs p95 3.1 h against 17.2 h |

### What the earlier runs taught (K6)

- **Before run 1** the validation ran 3,000 simulated hours and was 10-15% off Erlang C; at 30,000 hours it agreed
  within 3%. Near saturation, short simulations are noisy: run long enough before calling a model right or wrong.

## K7: backfilling a live table with a replica (`run-k7.sh`, runs 2 and 3)

**Status: tested.** `run-k7.sh` (1 check of five conditions) passed on runs 1, 2 and 3 of the final version on
2026-12-02 (PostgreSQL 18.7). **Time:** about 2 minutes. Needs Docker and Python 3.

```bash
bash labs/21-system-design/run-k7.sh
RCPUS=0.5 LAGMAX=16777216 bash labs/21-system-design/run-k7.sh
```

A primary `k7-p` and a streaming replica `k7-r` (pg_basebackup, `--cpus 0.2` by default, an analogue of a slower
replica) on the internal network `k7-net`, with volumes `k7-p` and `k7-r`, all removed at the end. Three 2-million-row
tables; the backfill procedure `backfill(tbl, batch, maxlag)` commits each batch and pauses while replica lag exceeds
`maxlag`. pgbench updates random rows of the same table at 50 a second; lag is sampled every half second.

| Case | Measured (runs 2 and 3) |
|---|---|
| one UPDATE | 4.2-4.4 s; live updates waited up to 3.2-3.4 s; replica 374-385 MB behind, 11.5-12.4 s to catch up |
| batches of 50,000, unthrottled | 5.3-5.5 s; live p99 13.7-17.9 ms; replica 371-379 MB behind |
| batches, pause above 4 MB | 20.6-20.7 s, 143-145 pauses; replica at most 16.5-17.2 MB; live p99 21-113 ms |

### What the earlier runs taught (K7)

- **The first version** ran each batch as a separate `docker exec psql` from the host. That overhead paced the batches
  so slowly that the replica kept up and the throttle never paused, so the comparison measured the harness, not
  batching. The batches now run inside the server in a procedure. With half a CPU and a 16 MB threshold the throttle
  still never paused (the replica never fell that far behind between batches); the replica now has a fifth of a CPU
  and the threshold is 4 MB, both adjustable.

## K8: long-lived connections and a scale-out (`run-k8.sh`, runs 2 and 3)

**Status: tested.** `run-k8.sh` (1 check) passed on runs 1, 2 and 3 on 2026-12-02 (HAProxy 3.2.9). **Time:** about
2 minutes. Needs Docker and Python 3.

```bash
bash labs/21-system-design/run-k8.sh
```

Four backends `k8-a` to `k8-d` (`k8/backend.py`, HTTP/1.1 keep-alive), HAProxy `k8-lb` (`k8/haproxy.cfg`: an L4
frontend on 8001 and an L7 frontend on 8002, c and d declared disabled) and a client `k8-client` running
`k8/client.py` on the internal network `k8-net`; removed at the end. The client enables c and d through the runtime
API 10 s into each 30 s run.

| Case | Share on the new backends, last 10 s (runs 2 and 3) |
|---|---|
| L4, connections kept | 0% (a and b about 760 requests each, c and d none) |
| L4, 5-second maximum connection age | 49-50% |
| L7, connections kept | 50% |

## K9: one customer's limit across three gateway replicas (`run-k9.sh`, runs 2 and 3)

**Status: tested.** `run-k9.sh` (1 check) passed on runs 1, 2 and 3 of the final version on 2026-12-02, with
identical figures (HAProxy 3.2.9). **Time:** about 3 minutes. Needs Docker and Python 3.

```bash
bash labs/21-system-design/run-k9.sh
```

Gateways `k9-g1` to `k9-g3` (`k9/gateway.py`), a counter `k9-counter` (`k9/counter.py`, fixed one-second windows),
HAProxy `k9-lb` (`k9/haproxy.cfg`: round robin on 8001, source hashing on 8002) and a client `k9-client`
(`k9/client.py`, open loop) on the internal network `k9-net`; removed at the end.

| Case (limit 100/s, offered 200/s) | Admitted (runs 2 and 3) |
|---|---|
| local bucket, full limit on each replica | 200/s |
| local bucket, a third each, round robin | 100/s |
| local bucket, a third each, pinned | 33.3/s |
| shared counter | 100/s, p50 2.7 ms |
| counter down, fail open | 200/s, p50 52.7 ms |
| counter down, fail closed | 0/s |

### What the earlier runs taught (K9)

- **The first version** resolved the counter's name on every request. With the counter's container stopped, the
  lookup hung far beyond the 50 ms connect timeout and every request failed in both modes. The gateways now resolve
  the counter at start. That made the fail-closed case start its gateways while the counter was down, which failed to
  resolve, and the readiness probe (curl without `-m`) then hung on lookups of the missing gateways; the script now
  starts the fail-closed gateways before stopping the counter and gives the probe a 1-second limit. One attempt
  straight after an interrupted run printed nothing; it did not recur in the three later runs.

## K10: Alertmanager high availability (`run-k10.sh`, runs 2 and 3)

**Status: tested.** `run-k10.sh` (1 check of five conditions) passed on runs 1, 2 and 3 on 2026-12-02 (Prometheus
3.16.0, Alertmanager 0.35.0). **Time:** about 3 minutes. Needs Docker and Python 3.

```bash
bash labs/21-system-design/run-k10.sh
```

On the bridge network `k10-net` (not internal: Alertmanager's clustering picks its advertise address from a default
route; no host ports): a webhook receiver `k10-recv`, Prometheus `k10-prom` with an always-firing rule, and six
Alertmanagers in three setups (`k10/am-a.yml`, `am-b.yml`, `am-c.yml`). Notifications are saved to
`out/k10-DATE-TIME/`; everything else is removed at the end.

| Setup | 60 s all up | 60 s with am1 and am5 stopped |
|---|---|---|
| a. clustered, Prometheus sends to both | 4 (from am1) | 4 (from am2) |
| b. not clustered, sends to both | 10-12 (5-6 from each) | 9-12 |
| c. clustered, sends to am5 only | 4 (from am5) | 0 |

The clustered pairs sent 4 a minute where each unclustered instance sent 5-6 with the same timers; the lab does not
explain the difference.

## K11 and K12: training and fine-tuning designs (`run-k11.sh`)

**Status: tested.** 10/10 checks on runs 1 and 2 of the final script on 2026-12-20, identical output. Earlier versions
compared the simulation only with a first-order estimate, which is five points off at 4-hour checkpoint intervals; the
exact formula was added.

```bash
bash labs/21-system-design/run-k11.sh   # Python 3 only; a few seconds
```

- `k11sim.py`: useful share of a training job's time against job size, checkpoint interval, hang detection, spare nodes
  and save time. The failure rate comes from Meta's Llama 3 paper; the other inputs are assumptions at the top of the file.
- `k12sim.py`: fine-tuning loops sharing one pool of GPUs, with and without early submission, and a greedy tenant under
  two orders of service. All sizes are assumptions.
