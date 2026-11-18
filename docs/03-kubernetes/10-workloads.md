# C10 Workloads and rollouts

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-18
**Prerequisites:** [C7](07-controllers.md) (controllers, owner references), [C8](08-kubelet.md)
(probes, termination), [C6](06-scheduler.md) (spread, PDBs and preemption),
[B6](../02-life-of-a-request/06-failures-and-timing.md#3-graceful-shutdown-and-the-endpoint-removal-race)
(the shutdown race).

**Progress**

- [ ] I can choose between Deployment, StatefulSet, DaemonSet and Job, and say what each guarantees
- [ ] I can predict pod counts during a rollout from `maxSurge` and `maxUnavailable`
- [ ] I can make a rolling update error-free and explain each piece
- [ ] I can explain how rollouts get stuck, what a PDB does and does not protect, and how Jobs retry
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Most production changes are rollouts, and most self-inflicted outages happen during one: a release that
drops requests, a rollout that hangs at one pod for an hour, a StatefulSet that will not recover after a
revert, a node drain that never finishes, a batch Job that retries a bug six times. Each workload
controller makes specific promises; knowing exactly which ones, and which it does not make, is what
separates "it usually works" from a platform that changes safely many times a day.

## Mental model

| Controller | For | Guarantees | Does not guarantee |
|---|---|---|---|
| Deployment (via ReplicaSets) | stateless, interchangeable replicas | N replicas of the current template; rolling replacement within surge and unavailability bounds; history and undo | which pod gets traffic; zero errors (that needs probes and shutdown handling) |
| StatefulSet | members with identity | stable name, DNS name and volume per ordinal; ordered start, scale-down and update (by default) | at most one copy per identity during a partition; data replication; ordered deletion of the whole set; recovery from a bad revision (OrderedReady) |
| DaemonSet | one pod per (eligible) node | a pod on every matching node, cordoned and not-ready ones included; tainted ones only if tolerated | anything about nodes it does not match |
| Job (and CronJob) | run to completion | completions, retries with back-off, failure policies, indexes | exactly-once execution: a pod can run twice |

All of them are controllers ([C7](07-controllers.md)): they compare a template and a count with the pods
they own and make one step at a time. A rollout is just the Deployment controller scaling two
ReplicaSets (old and new template hash) up and down within its bounds.

## How it actually works

### Error-free rolling updates (measured)

The lab's app is a busybox web server that starts listening 4 s after its container starts and exits the
moment it receives SIGTERM, a realistic worst case. Four replicas on two workers, `maxSurge: 1`,
`maxUnavailable: 0`; a load generator inside the cluster opened a new connection per request to the
Service, about 20 a second, for 45 s while `kubectl rollout restart` replaced every pod:

| Configuration | Requests OK | Failed |
|---|---|---|
| Steady state, no rollout (5 s) | 75 to 93 | 0 |
| No readiness probe | 641 to 729 | 38 to 47 |
| Readiness probe (`tcpSocket`, every 1 s) | 636 to 745 | 3 to 5 |
| Readiness probe + `preStop` sleep 3 s | 783 to 811 | 0 in five of six runs, 1 in one |

(Ranges over two probe runs and four lab runs. The load generator counts totals only, so which window
each failure came from is inferred from the configuration that removed it. The one failure with the
preStop wait shows that 3 s was usually, not always, enough even on a two-node cluster.)

The two failure windows are different:

1. **Start-up.** Without a readiness probe a pod counts as ready as soon as its container starts, so the
   Service sends it traffic 4 s before it listens. The rollout's accounting is fooled too: a pod that
   does not yet listen counts as available, so `maxUnavailable: 0` holds on paper while real capacity
   drops. A readiness probe (here `tcpSocket` every second) fixes both.
2. **Shutdown.** The old pod gets SIGTERM while kube-proxy on each node is still removing it
   ([B6](../02-life-of-a-request/06-failures-and-timing.md#3-graceful-shutdown-and-the-endpoint-removal-race));
   an app that exits at once refuses the requests that arrive in that gap. A `preStop` wait (the built-in
   `sleep` action, 3 s here) keeps it serving until the endpoint removal has propagated. In production,
   with cloud load balancers that take seconds to deregister, the wait must be longer, and the app must
   also drain in-flight requests on SIGTERM ([C8](08-kubelet.md#what-kubectl-delete-pod-does)).

### maxSurge and maxUnavailable (measured)

`maxSurge` is how many pods above `replicas` may exist; `maxUnavailable` how many below `replicas` may be
unavailable (available = ready for `minReadySeconds`). Percentages round surge up and unavailability
down; they cannot both be 0 (if percentages only round to 0 and 0, the controller uses 1 for
unavailability). The default is 25% and 25%. Terminating pods do not count against the surge, so the
real number of pods can be higher while old pods run their preStop hooks. Sampling a 4-replica rollout
with one `kubectl` call every few hundred milliseconds until `rollout status` returned:

| `maxSurge` / `maxUnavailable` | Most non-terminating pods | Fewest ready pods | Most pods including terminating |
|---|---|---|---|
| 1 / 0 | 5 | 4 | 6 |
| 0 / 1 | 4 | 3 | 6 |
| 25% / 25% (rounds to 1 / 1) | 5 | 3 | 7 |
| 2 / 2 | 6 | 2 | 9 |

In every run the samples reached the bounds and never passed them: at most `replicas + maxSurge`
non-terminating pods, at least `replicas − maxUnavailable` ready ones. Sampling cannot prove that no
brief excursion was missed, but the controller computes exactly these bounds. The last
column is why surge capacity must cover terminating pods too: old pods in their 3 s preStop wait still
held CPU and memory while their replacements started.

`1/0` is the safe default for small services (never below capacity, needs room for one extra pod);
`0/1` needs no extra capacity but runs one pod short; larger values trade capacity margin for speed.
`minReadySeconds` makes a new pod count as available only after it has been ready that long, which
catches pods that crash soon after starting.

### How rollouts get stuck

A new ReplicaSet that never becomes available stops the rollout, because the controller will not take
old pods below `replicas − maxUnavailable`. Common causes: a bad image, a readiness probe that never
passes, crash loops, insufficient capacity or quota for the surge pod, a missing Secret or ConfigMap. The
Deployment reports it when no progress has been made for `progressDeadlineSeconds` (default 600 s),
counted from the last progress, not from the start of the rollout; the deadline is not checked while the
Deployment is paused (and `rollout undo` is refused while paused).

In the lab, with `progressDeadlineSeconds: 20`, an image tag that does not exist left one new pod in
`ImagePullBackOff` and the four old pods serving: 79 requests during the stuck rollout, none failed,
because `maxUnavailable: 0` keeps full capacity. After 21 s `kubectl rollout status` exited with
"deployment "web" exceeded its progress deadline", and the Deployment showed `Progressing=False`,
reason `ProgressDeadlineExceeded`, `replicas=5 ready=4 updated=1`. `kubectl rollout undo` restored
`busybox:1.37` and `Progressing=True NewReplicaSetAvailable`.

Nothing rolls back automatically: the condition is a signal for `kubectl rollout status` (which exits
non-zero), CD tools and alerts. `kubectl rollout undo` re-applies the previous ReplicaSet's template.
A rollout scales the old ReplicaSet down, and the ReplicaSet controller deletes the pods directly, not
through the eviction API: **PodDisruptionBudgets do not limit rollouts**, only `maxUnavailable` does.
The other strategy, `Recreate`, deletes all old pods before creating new ones, for apps that cannot run
two versions at once.

### StatefulSets

A StatefulSet gives each ordinal a stable name (`db-0`, `db-1`, ...), a DNS name through a headless
Service (`db-1.db.NAMESPACE.svc.cluster.local`) and its own PVC from `volumeClaimTemplates`. With the
default `podManagementPolicy: OrderedReady`, pods are created one at a time, each after the previous one
is Running and available (Ready for `minReadySeconds`), and removed in reverse order on scale-down;
deleting the whole StatefulSet gives no order (scale it to 0 first if order matters). A pod's DNS record
appears once it is ready, unless the Service sets `publishNotReadyAddresses`. Measured, three replicas
with a 2 s readiness delay:

- Created at 15:03:31, 15:03:37 and 15:03:43, each the second its predecessor became Ready; three PVCs
  `Bound`. With `podManagementPolicy: Parallel`, three pods were created in the same second.
- `db-1.db.c10.svc.cluster.local` resolved to `db-1`'s pod IP.
- Deleting `db-1` brought back a pod with the same name and a new uid, and its volume still held the
  line it wrote on first start.
- **A broken update.** The template was changed so the container exits at start. The controller updated
  `db-2` first (reverse order), which crash-looped; `db-0` and `db-1` stayed on the old revision and the
  rollout stopped. The template was then reverted: the StatefulSet's `updateRevision` went back to the
  good revision, but 60 s later `db-2` was still on the broken revision, not ready, restarting. Only
  deleting it by hand recreated it on the good revision. The documentation warns about exactly this
  ("forced rollback"); it still happens on 1.37. It applies to `OrderedReady` with rolling updates and a
  pod that never becomes Running and Ready: the controller waits for that pod before doing anything
  else. A broken pod that still passes readiness is rolled back normally, and with `Parallel` the update
  loop is not blocked this way (not measured here).

What a StatefulSet does **not** give: it does not stop two pods with one identity during a network
partition (a pod on an unreachable node stays `Terminating`, and force-deleting it can start a second
copy, [C8](08-kubelet.md#what-kubectl-delete-pod-does)); it does not replicate data (the application
does); it does not delete PVCs when scaled down or deleted unless
`persistentVolumeClaimRetentionPolicy` says so; and, as measured, it does not repair a pod stuck on a
bad revision after you revert. For a pod stuck `Terminating` on a dead node, the supported recovery is
the `node.kubernetes.io/out-of-service` taint (non-graceful node shutdown), which force-deletes its pods
and detaches their volumes once you know the node is down. Updates go in reverse ordinal order, one pod at a time;
`updateStrategy.rollingUpdate.partition` holds pods below an ordinal back for canaries, and
`maxUnavailable` for StatefulSets (feature gate `MaxUnavailableStatefulSet`, beta and on in this 1.37
cluster per the API server's `kubernetes_feature_enabled` metric) lets several update at once.

### DaemonSets

A DaemonSet runs one pod on every node its template can go to. The lab's had no tolerations and ran on
both workers but not on the control plane (`desiredNumberScheduled: 2`), because nothing tolerated the
control-plane taint. The controller pinned each pod to its node with a `matchFields` node affinity on
`metadata.name`, and added tolerations: `node.kubernetes.io/not-ready` and `unreachable` with effect
`NoExecute` and no `tolerationSeconds` (printed empty), so taint-based eviction never removes them from a
failing node (kubelet pressure eviction, preemption and node deletion still can); and `disk-pressure`,
`memory-pressure`, `pid-pressure` and `unschedulable` with `NoSchedule`, so they still start on cordoned
nodes, which is why `kubectl drain` needs `--ignore-daemonsets`. Pods with `hostNetwork: true` also get
`node.kubernetes.io/network-unavailable` (not in this lab).

DaemonSet updates are rolling by default (`maxUnavailable: 1`, or `maxSurge` to start the new pod first
on each node) or `OnDelete`.

### Jobs

Measured:

- An Indexed Job (`completions: 3`, `parallelism: 3`) gave its pods `JOB_COMPLETION_INDEX` 0, 1 and 2
  and the hostnames `indexed-0` to `indexed-2`; `status.completedIndexes` was `0-2`. With
  `ttlSecondsAfterFinished: 30` the Job was deleted 30 s after it completed.
- `backoffLimit: 2` with a pod that always exits 1: three pods, started 0, 10 and 30 s after the first
  (back-off 10 s, then 20 s), then `BackoffLimitExceeded`.
- A `podFailurePolicy` rule `FailJob` on exit code 42 failed the Job after one pod, reason
  `PodFailurePolicy`, despite `backoffLimit: 6`.

The lab also checked the API server's `kubernetes_feature_enabled` metric: `JobManagedBy` (handing a
Job to an external controller such as MultiKueue) has an empty stage, that is GA, and
`JobBackoffLimitPerIndex`, `JobSuccessPolicy`, `JobPodReplacementPolicy` and `JobPodFailurePolicy` are not
listed at all, consistent with gates removed after graduation (the Kubernetes "removed feature gates"
page records when); absence alone does not prove it.

A Job runs pods until `completions` succeed, `parallelism` at a time. Failed pods are retried with
exponential back-off (10 s, doubling, capped at 6 minutes) until `backoffLimit` failures (default 6).
`podFailurePolicy` (which needs `restartPolicy: Never`) decides per exit code or pod condition: `FailJob`
stops at once for a bug that a retry cannot fix, `FailIndex` fails only that index (with
`backoffLimitPerIndex`), `Ignore` does not count a failure (for example pods disrupted by preemption or a
drain, matched with the `DisruptionTarget` condition), and `Count` counts it as usual; failures that match
no rule are counted. Indexed Jobs give each pod an
index (`JOB_COMPLETION_INDEX`, also in the pod's hostname) for static work partitioning, and
`backoffLimitPerIndex` retries indexes independently. `activeDeadlineSeconds` caps the whole Job;
`ttlSecondsAfterFinished` deletes it later. Pods can run more than once: a retry after a node failure, or a replacement created while the old pod
is still terminating (`podReplacementPolicy: TerminatingOrFailed`, the default without a
`podFailurePolicy`; with one, the default and only allowed value is `Failed`, which waits until the old
pod reaches a terminal phase), so the work must be idempotent. CronJobs add `concurrencyPolicy` (`Allow`, `Forbid`, `Replace`),
`startingDeadlineSeconds` and `timeZone`.

### PodDisruptionBudgets

A PDB limits **voluntary evictions through the eviction API**: `kubectl drain`, cluster autoscaler
scale-down, the descheduler, node upgrades that drain. It does not limit deleting pods directly,
Deployment rollouts, node failures, OOM kills, or kubelet evictions, and the scheduler's preemption
respects it only on a best-effort basis ([C6](06-scheduler.md#priority-and-preemption)).

Measured, with the 4-replica `web` Deployment (two pods on the drained worker):

- `minAvailable: 4` gave `disruptionsAllowed: 0`. `kubectl drain` cordoned the node, then every
  eviction was refused ("Cannot evict pod as it would violate the pod's disruption budget"; drain retries
  each pod every 5 s, 4 times per pod here) until its 20 s timeout (the default `--timeout` is 0, which
  means forever); calling the eviction API directly returned `429 TooManyRequests`.
- With `maxUnavailable: 1` the same drain evicted the two pods within the budget (one refusal while the
  first replacement was starting) and finished in 9 s.
- The drain also evicted StatefulSet pods, which have no PDB here. In the first run `db-0` and `db-2` had
  been on that node: `db-0` stayed `Pending` ("1 node(s) didn't match PersistentVolume's node
  affinity", because kind's `local-path` volumes live on one node and it was cordoned), and `db-2` was
  not recreated at all, because `OrderedReady` waits for `db-0`. Two of three members down is a quorum
  loss. They ran again after `kubectl uncordon`. A StatefulSet needs its own PDB and members spread over
  nodes, and node-local or zonal volumes turn a drain into an outage for that member. Two later runs confirmed it: right after the drain the
StatefulSet had 1 of 3 pods ready, `db-0` Pending and `db-2` not yet recreated.

`minAvailable` equal to the replica count (or `maxUnavailable: 0`) blocks every drain forever; use
`maxUnavailable: 1` or a percentage. Pods that are Pending, already terminal or already being deleted
are not protected by a budget, and a pod matched by two PDBs cannot be evicted at all (the API returns
an error). Running-but-unready pods are evictable by default only while the budget is met
(`unhealthyPodEvictionPolicy: IfHealthyBudget`); `AlwaysAllow` lets them be evicted even when the budget
is exhausted, so a crash-looping app does not block node
maintenance.

## Hands-on

```bash
bash labs/09-graceful-shutdown/run-c10.sh                  # about 15 minutes; a three-node kind cluster
KEEP_CLUSTER=1 bash labs/09-graceful-shutdown/run-c10.sh   # keep cluster c10 to explore
```

Commands to know:

```bash
kubectl rollout status deploy/NAME; kubectl rollout history deploy/NAME; kubectl rollout undo deploy/NAME
kubectl get deploy NAME -o jsonpath='{.status.conditions}'          # Progressing / Available
kubectl rollout pause deploy/NAME; kubectl rollout resume deploy/NAME
kubectl get sts NAME -o jsonpath='{.status.currentRevision} {.status.updateRevision}'
kubectl get job NAME -o jsonpath='{.status}'                          # succeeded, failed, completedIndexes
kubectl get pdb -A                                                   # ALLOWED DISRUPTIONS
kubectl drain NODE --ignore-daemonsets --delete-emptydir-data --timeout=5m; kubectl uncordon NODE
```

Break-it exercises (predict first; the [lab page](../labs/graceful-shutdown.md) lists the files):

1. Set `START_DELAY` to 20 with the readiness probe in place. What happens to errors and to rollout time?
2. Set `minReadySeconds: 10` on the Deployment. How long does a rollout take, and why?
3. Give the StatefulSet `updateStrategy.rollingUpdate.partition: 2` and change its template. Which pods
   change?
4. Add `podFailurePolicy` with `Ignore` on the `DisruptionTarget` condition to a long Job and drain its
   node. Does the failure count?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Errors during every deploy | No readiness probe, or no preStop wait / drain on SIGTERM | Error spikes aligned with pod starts or stops | Readiness probe, preStop wait, drain on SIGTERM |
| Rollout hangs at one new pod | New pods never available (image, probe, crash, capacity) | `Progressing=False ProgressDeadlineExceeded`; new pod's waiting reason | Fix and roll forward, or `rollout undo` |
| Rollout slower than expected | `maxSurge`/`maxUnavailable` 1, `minReadySeconds`, slow readiness | Pods per revision over time | Tune bounds for the service's size |
| StatefulSet stuck after a revert | Pod on a broken revision is not replaced | `updateRevision` back to good, one pod still on the bad revision | Delete the broken pod |
| StatefulSet pod Pending after a drain | Local or zonal volume pins the pod to a node or zone | `FailedScheduling` with volume node affinity | Uncordon, or volumes that can move; plan drains per zone |
| Drain never finishes | PDB allows 0 disruptions, or unhealthy pods count against it | `Cannot evict pod as it would violate the pod's disruption budget`; 429 | `maxUnavailable: 1`; `unhealthyPodEvictionPolicy: AlwaysAllow` |
| Job retried a bug six times | Default `backoffLimit` and `Count` | Failed pods with the same exit code | `podFailurePolicy` `FailJob` on that code |
| Job work done twice | Pod retried or replaced | Duplicate side effects | Idempotent work; `podReplacementPolicy: Failed` |

## Trade-offs and alternatives

- **Deployment or StatefulSet for something with state.** If replicas are interchangeable and share
  external storage, a Deployment is simpler; use a StatefulSet only when each member needs its own
  identity or volume. Operators wrap StatefulSets with the knowledge they lack (failover, fencing).
- **Rolling update or blue-green or canary.** Rolling is built in; progressive delivery tools (Argo
  Rollouts, Flagger) add traffic shifting and automatic rollback on metrics.
- **OrderedReady or Parallel.** Order matters for bootstrapping clusters; Parallel is faster when members
  can join in any order.
- **Strict PDBs.** They protect availability during maintenance and can block it entirely; budget so a
  drain can always make progress.

## Production concerns

- **Rollout safety**: readiness probes on every serving workload, a preStop wait sized to the slowest
  load balancer, drain on SIGTERM, and `progressDeadlineSeconds` wired into CD so a stuck rollout fails
  the pipeline.
- **Capacity for surge**: `maxSurge` needs headroom (and quota); without it new pods are Pending and the
  rollout stalls.
- **History**: `revisionHistoryLimit` (default 10) decides how far `undo` can go; GitOps makes the Git
  history the real one.
- **StatefulSet operations**: practice the "revert and delete the stuck pod" procedure; know which
  volumes are node-local before draining.
- **Jobs**: set `backoffLimit`, `activeDeadlineSeconds` and `ttlSecondsAfterFinished` on every Job;
  thousands of finished Jobs and pods slow the API server and controllers.

## Common misconceptions

- **"A PDB protects my rollout."** Rollouts are bounded by `maxUnavailable`, not by PDBs.
- **"Reverting a StatefulSet template fixes it."** Measured: the broken pod stays until deleted.
- **"A readiness probe is enough for zero-downtime deploys."** Measured: shutdown still dropped 3 to 5
  requests per rollout.
- **"A Job runs each pod exactly once."** Retries and replacements can run work twice.
- **"DaemonSet pods are evicted from NotReady nodes like others."** They tolerate the taints with no time
  limit, so taint-based eviction never removes them.

## Interview section

### Say it out loud (about 60 seconds)

> A Deployment rolls out by scaling a new ReplicaSet up and the old one down within maxSurge and
> maxUnavailable; with four replicas and 1 and 0, the lab never had fewer than four ready pods or more
> than five. Zero-error deploys need three things: a readiness probe so new pods get traffic only when
> they listen, a preStop wait so old pods keep serving while endpoints are removed, and draining on
> SIGTERM; in a lab that took a rollout under load from about 40 failed requests to zero in five runs
> out of six. A rollout that
> cannot progress reports ProgressDeadlineExceeded and stays put until you fix or undo it. StatefulSets
> give each pod a stable name, DNS record and volume, start in order, and do not repair a pod stuck on a
> bad revision after a revert. PDBs only limit evictions, such as drains, not rollouts or failures.

### Fundamental

**Q1. When do you use a Deployment, a StatefulSet, a DaemonSet and a Job?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** matching guarantees to needs.

**Strong answer.** A Deployment for interchangeable replicas: web servers, APIs, workers that share
external state; it gives rolling updates and undo. A StatefulSet when each member needs a stable
identity and its own volume (databases, quorum systems): pods `name-0`, `name-1` start in order, keep
their names, DNS records through a headless Service and PVCs across rescheduling. A DaemonSet for one pod
per node (log shippers, node agents, CNI), which also tolerates not-ready, unreachable and unschedulable
nodes. A Job for work that finishes (migrations, batch), with retries, failure policies and indexes; a
CronJob to schedule Jobs.

**Follow-ups.** *Can a Deployment use a PVC?* Yes, but all replicas share it, which with ReadWriteOnce
pins them to one node. *Why not a StatefulSet for everything?* Slower, ordered operations and manual
recovery you do not need for stateless pods.

**Weak answer:** "StatefulSets are for anything with a database connection."

</details>

**Q2. How does a rolling update work, and what do maxSurge and maxUnavailable do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the mechanics and the arithmetic.

**Strong answer.** The Deployment controller creates a ReplicaSet for the new template hash and scales
it up while scaling the old one down. `maxSurge` caps how many pods may exist above `replicas`,
`maxUnavailable` how many below `replicas` may be unavailable; percentages round surge up and
unavailability down. Measured on four replicas: 1/0 peaked at five pods with four always ready, 0/1
never exceeded four with three ready at worst, 25%/25% gave five and three, 2/2 six and two. A new pod
counts once it is ready (plus `minReadySeconds`).

**Follow-ups.** *Which is safer?* 1/0 keeps full capacity but needs room for a surge pod. *What
stops a rollout?* New pods that never become available.

**Weak answer:** "maxSurge is how fast the rollout goes."

</details>

### Senior

**Q3. Users see errors during every deploy. Walk through the fix.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** both failure windows, with evidence.

**Strong answer.** First find whether errors align with pod starts or stops. Start-up errors: pods
receive traffic before they can serve, because they have no readiness probe (or one that passes too
early); add a probe that reflects real readiness. Shutdown errors: the old pod exits on SIGTERM while
kube-proxy, ingress controllers and cloud load balancers still send to it; add a preStop wait longer
than the slowest consumer's update, make the app stop accepting, drain in-flight requests and close
keep-alives on SIGTERM, and size `terminationGracePeriodSeconds` to cover both. In a lab under load, a
rollout dropped about 40 requests without a readiness probe, 3 to 5 with one, and none in five of six
runs once a 3 s
preStop wait was added. Verify with a load test during a rollout in CI.

**Follow-ups.** *Why did the small cluster still fail with only a readiness probe?* The app exited
immediately and kube-proxy on the client's node had not yet removed the endpoint. *Long-lived
connections?* GOAWAY or `Connection: close` during the drain.

**Weak answer:** "Use maxUnavailable 0 and it will be zero-downtime."

</details>

**Q4. A StatefulSet rollout broke db-2. You reverted the template, but db-2 is still crash-looping. Why,
and what do you do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** StatefulSet update semantics and an operational procedure.

**Strong answer.** With the default `OrderedReady` policy and rolling updates, the controller replaces
pods one at a time from the highest ordinal and waits for each to be Running and Ready before going on.
A pod that never becomes ready on the bad revision blocks the controller, and the documentation says
that after reverting you must delete the pods it already tried to run with the bad configuration. In a
lab on 1.37, db-2 stayed on the broken revision for 60 s after the revert, while the StatefulSet's
`updateRevision` was already the good one; deleting db-2 brought it back on the good revision at once.
So: revert, confirm `updateRevision`, delete the stuck pod, watch it become ready. Check its PVC first if
the bad version may have written data.

**Follow-ups.** *How to avoid it?* Canary with `partition`, readiness that fails fast, test the update on
one replica. *Would Parallel help?* With `Parallel` the update loop does not wait on the stuck pod, so a
revert should replace it (the lab measured only `OrderedReady`); it applies only to a pod that never
becomes Ready.

**Weak answer:** "Delete the StatefulSet and recreate it."

</details>

### Staff

**Q5. Design the deployment standards for a platform with 300 services and several stateful systems.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** turning mechanics into enforceable defaults.

**Strong answer.** Stateless services: Deployments with readiness probes, preStop waits sized to the
slowest load balancer, drain on SIGTERM, `maxSurge: 25%`/`maxUnavailable: 0` (or 1/0 for small ones),
`progressDeadlineSeconds` wired to CD, and a PDB with `maxUnavailable: 1` or a percentage plus
`unhealthyPodEvictionPolicy: AlwaysAllow`; progressive delivery (canary with metric checks and automatic
rollback) for high-risk services. Stateful systems: operators over StatefulSets, partitioned canaries,
documented recovery for stuck pods, volumes chosen with drains and zone failures in mind, backups tested.
Batch: Jobs with `backoffLimit`, `podFailurePolicy` (FailJob on known-fatal exit codes, Ignore on
disruption), `activeDeadlineSeconds`, TTLs and idempotent work. Enforce with admission policy (C4), and
prove with a load test during rollout and during node drain in CI, counting errors.

**Follow-ups.** *How do you stop PDBs blocking upgrades?* Policy rejecting budgets that allow zero
disruptions. *Rollbacks with database migrations?* Expand-and-contract migrations so both versions run.

**Weak answer:** "Use Helm and the default chart values."

</details>

More entries: [interview bank, Kubernetes workloads](../interview-bank/kubernetes-workloads.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Rollout bounds (measured) | non-terminating pods ≤ replicas + maxSurge, ready ≥ replicas − maxUnavailable; 4 replicas: 1/0 → 5/4, 0/1 → 4/3, 25%/25% → 5/3, 2/2 → 6/2; terminating pods on top (up to 9) |
| Zero-error deploy (measured) | no readiness 38 to 47 failed, readiness 3 to 5, readiness + preStop 3 s: 0 in five of six runs |
| Stuck rollout (measured) | `Progressing=False ProgressDeadlineExceeded`; old pods keep serving with maxUnavailable 0; `rollout undo` |
| StatefulSet (measured) | ordered start; stable name, DNS, volume; Parallel all at once; reverted template does not fix a stuck pod: delete it |
| DaemonSet (measured) | not-ready/unreachable NoExecute with no time limit; unschedulable tolerated; per-node `matchFields` affinity |
| Jobs (measured) | back-off 10 s, 20 s; `FailJob` on exit code; indexed hostnames `name-N`; TTL deletes |
| PDB (measured) | 0 allowed: drain blocked, eviction 429; `maxUnavailable: 1`: one at a time; not applied to rollouts |
| Defaults | maxSurge/maxUnavailable 25%; progressDeadlineSeconds 600; revisionHistoryLimit 10; backoffLimit 6 |

## Self-check

<details markdown="1"><summary>1. Why did a readiness probe alone not remove all errors?</summary>

The app exited on SIGTERM while kube-proxy was still sending it new connections; the preStop wait covers
that window.

</details>

<details markdown="1"><summary>2. With 4 replicas and maxSurge 25%, maxUnavailable 25%, what are the bounds?</summary>

Surge rounds up to 1 and unavailability down to 1: at most 5 pods, at least 3 ready.

</details>

<details markdown="1"><summary>3. Why did the stuck rollout not cause errors?</summary>

`maxUnavailable: 0` kept all four old pods while the one new pod never became ready.

</details>

<details markdown="1"><summary>4. Why did db-2 need to be deleted by hand?</summary>

With `OrderedReady`, the StatefulSet controller waits for a pod that is not Running and Ready before it
does anything else, so it never got to replacing db-2 with the reverted revision.

</details>

<details markdown="1"><summary>5. Why did the drain with minAvailable 4 of 4 never finish?</summary>

The budget allowed 0 disruptions, so every eviction was refused with 429 until the timeout.

</details>

## Sources

- Kubernetes documentation: Deployments (rolling update, progress deadline, rollback). <https://kubernetes.io/docs/concepts/workloads/controllers/deployment/>
- Kubernetes documentation: StatefulSets (guarantees, update strategies, forced rollback). <https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/>
- Kubernetes documentation: DaemonSets. <https://kubernetes.io/docs/concepts/workloads/controllers/daemonset/>
- Kubernetes documentation: Jobs (back-off, pod failure policy, indexed jobs, TTL); CronJobs. <https://kubernetes.io/docs/concepts/workloads/controllers/job/>, <https://kubernetes.io/docs/concepts/workloads/controllers/cron-jobs/>
- Kubernetes documentation: disruptions and PodDisruptionBudgets; safely drain a node. <https://kubernetes.io/docs/concepts/workloads/pods/disruptions/>, <https://kubernetes.io/docs/tasks/administer-cluster/safely-drain-node/>
- Kubernetes documentation: API-initiated eviction. <https://kubernetes.io/docs/concepts/scheduling-eviction/api-eviction/>
