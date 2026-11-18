# C9 Requests, limits, QoS, throttling and OOM

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-18
**Prerequisites:** [A4](../01-foundations/04-cgroups-namespaces.md) (cgroup v2 files),
[A2](../01-foundations/02-cpu-scheduling.md) (CFS, weights and bandwidth), [A3](../01-foundations/03-memory.md)
(the OOM killer), [C6](06-scheduler.md) (requests and allocatable), [C8](08-kubelet.md) (eviction).

**Progress**

- [ ] I can map each request and limit to the cgroup file it becomes, and say what each file does
- [ ] I can explain why a pod is throttled at a low average CPU, and argue for or against CPU limits
- [ ] I can derive a pod's QoS class and say how it changes OOM scores, eviction and cgroup placement
- [ ] I can explain container OOM kills, `memory.oom.group` and in-place resize
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Requests and limits are the most copied and least understood lines in Kubernetes YAML. They decide where
pods run, how CPU is shared under contention, when a container is throttled, which process the kernel
kills when memory runs out, and which pods the kubelet evicts first. The classic incidents all come from
here: latency spikes from CPU throttling on a mostly idle service, `OOMKilled` restarts nobody can
reproduce, a node that fell over because nothing had requests, and a "Guaranteed" pod that was not.

## Mental model

```text
                 scheduler (C6)        kubelet → cgroup v2 (pod slice, container scope)       kernel effect
requests.cpu  ── fits on allocatable ─ cpu.weight                                             share of CPU under contention
limits.cpu    ──                     ─ cpu.max = quota per 100 ms period                      throttling when the quota is used up
requests.mem  ── fits on allocatable ─ oom_score_adj (Burstable); memory.high input           OOM victim choice; eviction ranking
limits.mem    ──                     ─ memory.max (and memory.high with MemoryQoS)            OOM kill inside the container
                                       QoS class: Guaranteed / Burstable / BestEffort         slice, oom_score_adj, eviction order
```

Requests are a **promise and a weight**: the scheduler only places a pod where its requests fit, and
under contention CPU is shared in proportion to them. Limits are a **ceiling**: CPU above the limit is
throttled, memory above the limit gets the container OOM-killed. Neither looks at actual usage when the
pod is placed.

## How it actually works

### From YAML to cgroup files (measured)

The lab ran three pods on a 32-CPU, 16 GB kind node with kind's default kubelet configuration, and read
their cgroups from the node:

| Pod | Resources | QoS | Pod `cpu.weight` | Container `cpu.weight` | `cpu.max` | `memory.max` | `oom_score_adj` |
|---|---|---|---|---|---|---|---|
| guaranteed | 500m / 128Mi, limits equal | Guaranteed | 20 | 59 | `50000 100000` | 134217728 | -997 |
| burstable | requests 250m / 64Mi, limits 1 / 256Mi | Burstable | 10 | 35 | `100000 100000` | 268435456 | 996 |
| besteffort | none | BestEffort | 1 | 1 | `max 100000` | `max` | 1000 |

With this default configuration every container and pod had `memory.high=max`, `memory.min=0` and
`memory.low=0`: only the limit reached the memory controller.

- **CPU limit → `cpu.max`**: quota and period in microseconds. 500m is 50 ms of CPU per 100 ms
  period, across all the container's threads together; no limit is `max`.
- **CPU request → `cpu.weight`**, through two different conversions. The kubelet sends the CRI a cgroup
  v1 style "shares" value (milliCPU × 1024 / 1000). For pod and QoS slices, which it writes itself, it
  uses the old linear map `1 + ((shares − 2) × 9999) / 262142`: 500m → 512 shares → **20**, 250m →
  **10**. The container scope is written by runc from the same shares, and recent runc (1.3.2 and later,
  1.4.3 on this node; crun has the same change) uses a newer non-linear conversion designed so that
  1,024 shares map to the default weight 100: 512 → **59**, 256 → **35**. Weights only matter relative
  to siblings: pod slice weights decide sharing between pods (and, for Guaranteed pods, against the
  `burstable` and `besteffort` slices next to them); container weights decide sharing inside a pod, and
  with the non-linear map 500m and 250m containers share about 1.7:1, not 2:1. BestEffort gets 1.
- **Memory limit → `memory.max`**, the hard ceiling.
- **`oom_score_adj`** by QoS: Guaranteed -997, BestEffort 1000, Burstable
  `1000 − 1000 × memory request / node capacity`, which the kubelet's code clamps to 3..999 (the
  documentation says at least 2): 1000 − 1000 × 64 MiB / 16 GB = 996. Node-critical pods get -997
  whatever their class. The kernel's score is roughly a process's share of memory plus this adjustment,
  so a small adjustment protects only memory up to the request: processes using far more than their
  request are the likeliest victims of a node-level OOM, Guaranteed and node-critical ones the least
  likely; the order is not strict.
- **Placement**: Guaranteed pods sit directly under `kubepods`, the others under the `burstable` and
  `besteffort` slices. The kubelet keeps the burstable slice's weight at the linear map of the sum of
  all Burstable pods' CPU requests (measured: 47 for 1,200m including kind's system pods), and the
  `kubepods` cgroup at the node's allocatable (weight 1250 for 32 CPUs, `memory.max` 16,610,664,448 =
  allocatable memory, because `enforceNodeAllocatable: [pods]`).

### MemoryQoS: memory.high, memory.min and memory.low

MemoryQoS is beta and on in 1.37 (per the kubelet's `kubernetes_feature_enabled` metric), but on this
kind node its settings were unset: `/configz` had no `memoryThrottlingFactor` at all and
`memoryReservationPolicy: None`, hence the `max`/0/0 above. The lab then added
`memoryThrottlingFactor: 0.9` and `memoryReservationPolicy: TieredReservation` to the kubelet's config
file, restarted it and created the pods again:

| Pod | `memory.high` (container) | `memory.min` (container / pod) | `memory.low` (container / pod) |
|---|---|---|---|
| guaranteed | `max` | 134217728 / 134217728 | 0 / 0 |
| burstable | 248299520 | 0 / 0 | 67108864 / 67108864 |
| besteffort | 14949597184 | 0 / 0 | 0 / 0 |

- **`memory.high`** = `request + factor × (limit − request)`, page-aligned and set on containers only:
  64 MiB + 0.9 × 192 MiB = 248,299,520 bytes exactly. Guaranteed has none (request = limit). BestEffort
  has no limit, so the `kubepods` ceiling stands in for it: 0.9 × 16,610,664,448 = 14,949,597,184.
  Above `memory.high` the kernel throttles the container and reclaims its memory hard instead of
  killing it.
- **`TieredReservation`** turns memory requests into protection: `memory.min` (hard protection from
  reclaim) for Guaranteed containers and pods, `memory.low` (best-effort protection) for Burstable ones,
  and the QoS slices carry the sums (`kubepods` `memory.min` 505,413,632, burstable slice `memory.low`
  371,195,904, the lab's pods plus kind's system pods). Without it, a memory request reserves nothing at
  run time.

Upstream documentation gives 0.9 as the throttling factor's default; this 1.37 kubelet did not apply
one until it was configured, so check `/configz` on your own nodes rather than assuming either.

### QoS classes

- **Guaranteed**: every container, init containers included, has CPU and memory limits equal to its
  requests (a container with only limits gets requests copied from them).
- **BestEffort**: no container has any CPU or memory request or limit.
- **Burstable**: everything else.
- With pod-level resources (beta and on in 1.37), a pod-level `resources` block decides the class.

The class drives the OOM score above, the kubelet's eviction order under node pressure
([C8](08-kubelet.md#eviction): first whether usage exceeds requests, then priority, then usage relative
to requests; BestEffort pods are always above their zero requests, so they usually go early, but a
high-priority BestEffort pod can outlast a low-priority Burstable pod that is over its request), and
eligibility for exclusive CPUs (the static CPU manager policy gives whole CPUs only to Guaranteed
containers with integer CPU requests; this node ran `cpuManagerPolicy: none`).

For scheduling and for the pod cgroup, a pod's request is the larger of its largest init container and
the sum of its app containers plus sidecars, plus the RuntimeClass's pod overhead if one is set
([C6](06-scheduler.md)).

### CPU throttling at a low average

CFS bandwidth control gives a container its quota per 100 ms period. When its threads have used it up,
they all wait for the next period, even if the node is idle. Averages hide this: a multi-threaded burst
can burn the whole quota in a fraction of the period.

The lab ran ten bursts, 2 s apart, each four parallel busy loops of about 0.1 s of CPU (calibrated on the
machine first), in three runs:

| | `cpu.max` | Mean burst | Max burst | Average use | Throttled periods | `cpu.pressure` "some" |
|---|---|---|---|---|---|---|
| unlimited | `max 100000` | 0.11 s | 0.12 s | 20 to 21% of one CPU | 0 of 0 | +0.00 to 0.01 s |
| limited | `100000 100000` (1 CPU) | 0.50 to 0.56 s | 0.68 to 0.82 s | 23 to 24% of one CPU | 51 of 137 to 55 of 151 | +3.46 to 3.84 s |

The limited container used under a quarter of its limit on average, yet every burst took about five
times longer: four threads used 100 ms of quota in about 25 ms of wall time, then waited 75 ms, period
after period. A probe run gave the same picture (0.62 s mean, 62 of 183 periods throttled, 25% average).
The limited container's measured CPU time was also higher (5.7 to 6.2 s against 4.2 to 4.4 s), more than
its quota allows during the bursts alone; the lab does not explain that, so treat it as unexplained.
`cpu.stat` (`nr_periods`, `nr_throttled`, `throttled_usec`) and the PSI file `cpu.pressure` show it; a
monitoring rule on `container_cpu_cfs_throttled_periods_total` over `container_cpu_cfs_periods_total`
catches it in production.

**Should you set CPU limits?** The trade-off:

- Without CPU limits, a container can use idle CPU; under contention it gets its weight's share, so its
  request is still protected. The risk is noisy neighbours using spare CPU that others then cannot burst
  into, and less predictable performance.
- With CPU limits, usage is capped and predictable, at the cost of throttling latency for bursty or
  multi-threaded work, and of runtimes that size thread pools from the CPU count they see.

A common default: always set CPU requests from measured usage; omit CPU limits for latency-sensitive
services, or set them well above the request; use limits equal to requests (Guaranteed) where you need
isolation or exclusive CPUs. The kernel's `cpu.max.burst` (accumulate unused quota) exists in the
cgroup (the lab's `cpu.stat` showed `nr_bursts=0`), but no pod or CRI field sets it.

### Memory: OOM inside the limit

Memory cannot be throttled like CPU. When a container's processes need more than `memory.max` and the
kernel cannot reclaim enough (page cache can be reclaimed, anonymous memory without swap cannot), the
kernel's OOM killer acts inside that cgroup. The kubelet reports `reason: OOMKilled`, exit code 137.

Since Kubernetes 1.32 on cgroup v2, the kubelet sets **`memory.oom.group=1`** on every container: an
OOM kill takes every process in the container, not just the largest. The lab's container started a
child shell that allocated about 100 MB under a 64 MiB limit; the result was `OOMKilled`, exit 137, and
the parent shell never printed its next line. The kubelet option **`singleProcessOOMKill: true`** turns
this off. The kernel's log confirms which mode ran: the default case logged a line saying the tasks in
the cgroup "are going to be killed due to memory.oom.group set". In the lab's control run, after adding
`singleProcessOOMKill: true` to the kubelet's config and restarting the kubelet, `memory.oom.group` was 0,
no such line appeared, `memory.events` showed `oom_kill 1` and `oom_group_kill 0`, the parent printed
`child-exit-137`, and the container kept running with 0 restarts. Group kills are the safer default (a
half-killed container, such as a server whose worker died, often looks healthy while broken); the
single-process mode suits supervisors that restart their own children.

Memory limits and requests also differ in what they protect: by default a memory request does not
reserve memory on the node at run time; only `memoryReservationPolicy: TieredReservation` turns it into
`memory.min` or `memory.low`, as measured above. Under node memory pressure the kubelet evicts, and the
kernel's node-level OOM killer uses the `oom_score_adj` values above.

### In-place resize

Since `InPlacePodVerticalScaling` graduated (the 1.37 kubelet reports it with an empty stage, that is,
GA), CPU and memory of a running pod change through the **`resize` subresource**; a plain update is
still refused. Each container's `resizePolicy` says whether a resource change needs a restart. Measured:

- A normal `kubectl patch` of the limits: refused, "pod updates may not change fields other than ...".
- CPU 250m/500m → 500m/1 with `restartPolicy: NotRequired`: `cpu.max` 50000 → 100000 and `cpu.weight` 35
  → 59 in the **same container** (same container ID, 0 restarts), `metadata.generation` and
  `status.observedGeneration` both 2, `status.containerStatuses[].resources` updated, and events
  `ResizeStarted` and `ResizeCompleted`.
- Memory limit 128Mi → 256Mi with `restartPolicy: RestartContainer`: `memory.max` 268435456 after 1
  restart (event "Container main resize requires restart").
- 64 CPUs on a 32-CPU node: refused at once with `403 Forbidden`, "node didn't have enough allocatable
  resources: cpu, requested: 64000, allocatable: 32000", so the kubelet never saw it. The documentation
  describes the kubelet's two outcomes for resizes it does receive: a `PodResizePending` condition with
  reason `Infeasible` (can never fit this node) or `Deferred` (fits the node, not its current free
  capacity, and is retried). The lab did not measure either; on 1.37 the request above was rejected
  before reaching the kubelet, which earlier releases left to the kubelet's `Infeasible`.

The QoS class cannot change through a resize. Vertical Pod Autoscaler can apply its recommendations this
way instead of evicting pods.

### Related features in 1.37

The lab read these stages from the kubelet's `kubernetes_feature_enabled` metric: `PodLevelResources`
beta and on (a `resources` block at pod level, shared by all containers), `KubeletPSI` GA (pressure
metrics per pod and container), `NodeSwap` GA (swap use is configured per node with
`memorySwap.swapBehavior`; this node's `/configz` had `memorySwap: {}` and `failSwapOn: false`, so no
swap for pods), `CustomCPUCFSQuotaPeriod` reported with an empty stage, that is GA (so `cpuCFSQuotaPeriod`
can be changed from its 100 ms default).

## Hands-on

```bash
bash labs/05-kubernetes-internals/run-c9.sh                  # about 4 minutes; a one-node kind cluster
KEEP_CLUSTER=1 bash labs/05-kubernetes-internals/run-c9.sh   # keep cluster c9 to explore
```

Commands to know:

```bash
kubectl get pod POD -o jsonpath='{.status.qosClass}'
kubectl describe node NODE | sed -n '/Allocated resources/,/Events/p'
# on the node: the container's cgroup and its files
cat /proc/$(crictl inspect -o go-template --template '{{.info.pid}}' CID)/cgroup
cat /sys/fs/cgroup/<path>/{cpu.max,cpu.weight,cpu.stat,cpu.pressure,memory.max,memory.high,memory.events}
kubectl patch pod POD --subresource resize -p '{"spec":{"containers":[{"name":"C","resources":{"limits":{"cpu":"1"}}}]}}'
kubectl get --raw /api/v1/nodes/NODE/proxy/metrics | grep kubernetes_feature_enabled
```

Break-it exercises (predict first; the [lab page](../labs/kubernetes-internals.md) lists the files):

1. Raise the limited pod's CPU limit to 4. What happens to the burst time and to `nr_throttled`?
2. Give the burstable pod a memory request equal to its limit but leave CPU unequal. Which QoS class is it?
3. Allocate 200 MB in the burstable pod (limit 256Mi, `memory.high` about 237 MiB). Does it get OOM-killed,
   and what does `memory.events` show?
4. Resize the guaranteed pod's CPU so request and limit differ. What does the API answer, and why?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Latency spikes, CPU looks low | CFS quota used up within each period by several threads | `nr_throttled`/`throttled_usec` rising, throttled-periods ratio, `cpu.pressure` | Remove or raise CPU limits; fewer threads; GOMAXPROCS/JVM sized to the limit |
| `OOMKilled`, exit 137, restarts | Container memory above `memory.max` | `lastState.terminated.reason`, `memory.events` `oom_kill`, kernel log | Raise the limit to measured peak plus margin; fix the leak; set runtime heap limits below it |
| Whole container dies when one worker overuses memory | `memory.oom.group=1` | `oom_group_kill` in `memory.events` | Intended; `singleProcessOOMKill` only for self-supervising containers |
| Node unstable, random pods killed | Pods without requests overcommit the node; node OOM | BestEffort pods, node OOM in `dmesg`, evictions | Requests for everything; LimitRange defaults; reserve system resources |
| Scheduler says Insufficient but node is idle | Requests far above use | Requests vs usage | Right-size requests (VPA recommendations) |
| Pod stays Burstable though "guaranteed" was intended | One container or one resource without equal request and limit | `status.qosClass` | Set both CPU and memory, requests equal to limits, in every container |
| Resize refused or pending | Plain update instead of `resize`; does not fit the node; QoS class would change | API error; `PodResizePending` condition | Use the subresource; resize within node capacity and class |

## Trade-offs and alternatives

- **CPU limits or not.** Predictability and cost control against throttling latency. Default: requests
  always; limits only where isolation is worth the latency, or equal to requests for exclusive CPUs.
- **Memory limits.** Almost always set them, close to measured peak, because the alternative failure is a
  node-level OOM that kills someone else. Limits equal to requests make memory behaviour predictable.
- **Guaranteed for everything.** Simple and protective, but wastes capacity for bursty workloads.
- **Static CPU manager.** Exclusive cores for latency-critical or NUMA-sensitive work, at the cost of
  packing efficiency.
- **VPA and in-place resize.** Requests that follow usage, without restarts for CPU; keep HPA and VPA
  off the same metric.

## Production concerns

- **Defaults**: a LimitRange per namespace so nothing runs as BestEffort by accident, and ResourceQuota
  for team budgets ([C6](06-scheduler.md) for how quota fails at admission).
- **Runtimes and limits**: JVMs and Go read cgroup limits (container-aware JVMs size the heap from
  `memory.max`; Go 1.25+ sets `GOMAXPROCS` from the CPU limit in `cpu.max`, if the module's `go.mod` says 1.25 or later,
and updates it periodically; it ignores requests), but older versions and other runtimes may
  not; check what yours sees.
- **Dashboards**: throttled-period ratio per container, `OOMKilled` restarts, requests against usage per
  namespace, node allocatable against requested.
- **System reservations**: `systemReserved`, `kubeReserved` and eviction thresholds keep the kubelet and
  runtime alive when pods misbehave (this kind node had none set).

## Common misconceptions

- **"A pod at 25% CPU cannot be throttled."** Measured: 52 of 148 periods throttled at 23% average.
- **"Requests reserve CPU and memory at run time."** They weight CPU and drive scheduling; memory is
  reserved only with `memoryReservationPolicy: TieredReservation` (measured: `memory.min`/`memory.low`).
- **"OOMKilled means the node ran out of memory."** Usually the container hit its own limit.
- **"Only the biggest process is killed."** On cgroup v2 with default settings the whole container is.
- **"Changing resources needs a restart."** Not for CPU with in-place resize.

## Interview section

### Say it out loud (about 60 seconds)

> Requests are what the scheduler fits on allocatable and what the kernel uses as CPU weight; limits
> become cgroup ceilings. A CPU limit is `cpu.max`, a quota per 100 ms period shared by all threads, so a
> multi-threaded burst can use it in 25 ms and then wait: in a lab, four-thread bursts under a 1-CPU limit
> took about 0.5 s instead of 0.11 s, with over a third of periods throttled at under a quarter of the limit. A memory limit is
> `memory.max`; exceeding it gets the container OOM-killed, and on cgroup v2 the whole container,
> because the kubelet sets `memory.oom.group`. QoS class comes from requests and limits: Guaranteed has
> `oom_score_adj` -997, BestEffort 1000, Burstable in between from its request. In-place resize changes
> CPU in the same container without a restart.

### Fundamental

**Q1. What is the difference between requests and limits, for CPU and for memory?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the mapping from fields to mechanisms.

**Strong answer.** Requests are used by the scheduler, which places a pod only where the sum of requests
fits allocatable, and at run time as weights: a CPU request becomes `cpu.weight`, so under contention
CPU is shared in proportion; a memory request influences the OOM score and eviction ranking but does not
reserve memory. Limits are ceilings: a CPU limit becomes `cpu.max`, a quota per 100 ms period, and the
container is throttled when it uses it up; a memory limit becomes `memory.max`, and the container is
OOM-killed when it cannot stay below it. In a lab, 500m became `cpu.max 50000 100000` and a 128Mi limit
`memory.max 134217728`.

**Follow-ups.** *What happens with no requests?* BestEffort: weight 1, `oom_score_adj` 1000, and
always over its (zero) request, so usually early in eviction, though priority comes first. *Can usage exceed requests?* Yes, up to the limit or the node's free capacity.

**Weak answer:** "Requests are the minimum and limits the maximum, both reserved."

</details>

**Q2. How is a pod's QoS class derived, and what does it change?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the rules and their consequences.

**Strong answer.** Guaranteed if every container has CPU and memory limits equal to requests;
BestEffort if no container has any; Burstable otherwise. It sets the cgroup slice, the `oom_score_adj`
(measured: -997, 996 for a 64 MiB request on a 16 GB node, 1000), the kubelet's eviction order under
node pressure, and eligibility for exclusive CPUs with the static CPU manager. One container without
limits, or memory set but not CPU, makes the pod Burstable.

**Follow-ups.** *Can a resize change it?* No. *Does Guaranteed mean never killed?* No: it is OOM-killed
at its own limit, and evicted last, not never.

**Weak answer:** "QoS is a priority field you set on the pod."

</details>

### Senior

**Q3. A service is throttled while its CPU graph shows 30% of its limit. Explain and fix.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** CFS bandwidth mechanics and a reasoned position on limits.

**Strong answer.** The limit is enforced per 100 ms period across all threads. A service with many
threads serving a burst can use the whole period's quota in a few milliseconds and then all threads wait
for the next period, so requests stall although the per-minute average is low. Evidence:
`nr_throttled` and `throttled_usec` in `cpu.stat`, or the throttled-periods ratio from cAdvisor, and
`cpu.pressure`. In a lab, a 1-CPU limit turned 0.11 s bursts of four threads into 0.50 to 0.52 s on average
with 51 of 137 periods throttled at 23% average use. Fixes: remove the CPU limit (keeping a good request) or
raise it well above the burst need, reduce parallelism, size runtime thread pools to the limit, or
spread bursts. Check the request is right so contention is still fair.

**Follow-ups.** *Why not just shorten the period?* It is a kubelet-wide setting (`cpuCFSQuotaPeriod`,
100 ms here; its feature gate reported GA in 1.37) and shorter periods add scheduler overhead. *What about `cpu.max.burst`?* The kernel supports it, Kubernetes does
not set it.

**Weak answer:** "The graph is wrong; throttling only happens at 100%."

</details>

**Q4. A pod keeps getting OOMKilled but its memory graph never reaches the limit. Why?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** OOM mechanics and measurement pitfalls.

**Strong answer.** The kill happens in the kernel within milliseconds of the peak, and metrics are
sampled every 15 to 60 s, so a short spike never shows. What counts is the cgroup's charge: anonymous
memory plus page cache and kernel memory that cannot be reclaimed, including tmpfs and memory-backed
`emptyDir`. With `memory.oom.group=1` (the default on cgroup v2) one child's spike kills the whole
container, as in a lab where a child allocating 100 MB under 64 MiB took its parent down too. Confirm with
`lastState.terminated.reason: OOMKilled`, `memory.events` (`oom_kill`, `oom_group_kill`) and the kernel
log, then set the limit from the measured peak (`memory.peak`), cap runtime heaps below the limit, and
look for spikes such as large requests or decompression.

**Follow-ups.** *Node OOM or container OOM?* The kernel log names the cgroup; node OOM also shows in node
events. *What about `memory.high`?* With MemoryQoS and a throttling factor it slows the container before
the limit, which can show as latency instead.

**Weak answer:** "The graph proves it was not memory; it must be a bug in Kubernetes."

</details>

### Staff

**Q5. Write the resource policy for a 500-service platform.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** turning mechanics into defaults, guardrails and a feedback loop.

**Strong answer.** Every container gets CPU and memory requests (LimitRange defaults, admission policy
to reject BestEffort outside batch namespaces). Memory limits always, set from measured peak plus margin,
with runtime heap limits below them. CPU limits off by default for latency-sensitive services, on where
cost isolation or multi-tenancy demands it, and equal to requests for workloads that need exclusive CPUs
with the static CPU manager. Requests follow usage through VPA recommendations, applied with in-place
resize where possible, reviewed against p95 usage. Quotas per team. Dashboards and alerts on throttling
ratio, OOM kills, requested versus used per namespace, and node allocatable. Node pools reserve system
resources and keep eviction thresholds. Changes are measured with load tests that watch tail latency,
not averages.

**Follow-ups.** *How do you stop teams setting huge requests?* Quota and showback by request.
*Guaranteed for databases?* Usually yes: predictable memory and CPU, last to be evicted.

**Weak answer:** "Set every limit to 2 CPUs and 4 GiB."

</details>

More entries: [interview bank, Kubernetes internals](../interview-bank/kubernetes-internals.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| CPU limit | `cpu.max` quota per 100 ms; 500m → `50000 100000` |
| CPU request | `cpu.weight`: pod slice linear map (500m → 20), container via runc 1.4 (500m → 59) |
| Memory | limit → `memory.max`; default 1.37 kind: no `memory.high`/`min`/`low`; with factor 0.9: `memory.high` = request + 0.9 × (limit − request) (BestEffort: kubepods ceiling); `TieredReservation`: `memory.min` (Guaranteed), `memory.low` (Burstable) |
| QoS (measured) | Guaranteed -997, Burstable `1000 − 1000 × request/capacity` (996, clamped 3..999), BestEffort 1000 |
| Throttling (measured) | 1-CPU limit, 4-thread bursts: 0.50 to 0.56 s vs 0.11 s, 51 to 55 periods throttled at 23 to 24% average |
| OOM (measured) | `memory.oom.group=1`: child's OOM kills the container (137, `OOMKilled`); `singleProcessOOMKill: true`: only the child |
| Resize (measured) | `resize` subresource; CPU in place, same container; memory with `RestartContainer`: 1 restart; 64 CPUs on 32: refused |
| 1.37 stages (measured) | InPlacePodVerticalScaling GA, MemoryQoS beta on, PodLevelResources beta on, KubeletPSI GA, NodeSwap GA, CustomCPUCFSQuotaPeriod GA |

## Self-check

<details markdown="1"><summary>1. Why were the pod slice's and the container's cpu.weight different for the same request?</summary>

The kubelet writes the pod slice with the old linear shares-to-weight map; runc writes the container
scope with its newer conversion (1,024 shares → 100).

</details>

<details markdown="1"><summary>2. Why did a container using 23% of its CPU limit get throttled?</summary>

Four threads used the 100 ms quota in about 25 ms of each busy period, then waited for the next period.

</details>

<details markdown="1"><summary>3. Why did the parent shell die when its child exceeded the memory limit?</summary>

The kubelet sets `memory.oom.group=1`, so the OOM killer kills every process in the container's cgroup.

</details>

<details markdown="1"><summary>4. Why did the BestEffort container have a memory.high once the factor was set?</summary>

MemoryQoS uses the `kubepods` ceiling (allocatable memory) as the limit for containers without one:
0.9 × 16,610,664,448, page-aligned.

</details>

<details markdown="1"><summary>6. Did the Guaranteed pod's 128Mi request reserve memory by default?</summary>

No: `memory.min` was 0 until `memoryReservationPolicy: TieredReservation` was set; then it was
134,217,728.

</details>

<details markdown="1"><summary>5. What did the CPU resize change, and what did it not?</summary>

`cpu.max` and `cpu.weight` changed in the same running container; the container ID and restart count
did not.

</details>

## Sources

- Kubernetes documentation: resource management for pods and containers. <https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/>
- Kubernetes documentation: pod quality of service classes. <https://kubernetes.io/docs/concepts/workloads/pods/pod-qos/>
- Kubernetes documentation: resize CPU and memory resources assigned to containers. <https://kubernetes.io/docs/tasks/configure-pod-container/resize-container-resources/>
- Kubernetes documentation: node-pressure eviction (OOM score adjustments). <https://kubernetes.io/docs/concepts/scheduling-eviction/node-pressure-eviction/>
- KEP-2570 Memory QoS with cgroup v2. <https://github.com/kubernetes/enhancements/tree/master/keps/sig-node/2570-memory-qos>
- Kubelet configuration reference (`memoryThrottlingFactor`, `singleProcessOOMKill`, `cpuCFSQuotaPeriod`). <https://kubernetes.io/docs/reference/config-api/kubelet-config.v1beta1/>
- Linux kernel documentation: control group v2 (cpu.max, cpu.weight, memory.high, memory.oom.group). <https://docs.kernel.org/admin-guide/cgroup-v2.html>
- Linux kernel documentation: CFS bandwidth control. <https://docs.kernel.org/scheduler/sched-bwc.html>
- runc releases (cgroup v2 CPU weight conversion). <https://github.com/opencontainers/runc/releases>
