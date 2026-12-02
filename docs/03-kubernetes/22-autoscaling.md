# C22 Autoscaling: HPA, VPA, KEDA, Cluster Autoscaler, Karpenter

**Reading time:** 30 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [C9](09-resources.md) (requests, limits, CPU throttling), [C6](06-scheduler.md) (pending pods),
[C21](21-extensibility.md) (controllers and their loops).

**Progress**

- [ ] I can say what each autoscaler reads, what it changes, and how long it takes
- [ ] I can compute an HPA decision and explain stabilisation and tolerance
- [ ] I can diagnose "the HPA does not scale" in two minutes
- [ ] I can scale a queue consumer from zero, and say what KEDA does that HPA does not
- [ ] I can choose between Cluster Autoscaler and Karpenter, and combine pod and node autoscaling safely

## Why this exists

Autoscaling is a chain of control loops, each with its own inputs and delays, and interviews probe the joints:
*why did HPA not scale? what is the formula? how do you scale on queue depth? Karpenter or Cluster Autoscaler?*
This chapter measures the pod-level loops on one kind node (HPA, KEDA, VPA and in-place resize) and covers node
autoscaling from documentation, because a kind node cannot buy more nodes. Lab:
`labs/08-autoscaling/run-c22.sh`, 2026-12-02, runs 2 and 3 passed on fresh clusters (run 1 measured everything, then failed in its final analysis
because the script used `load`, a gawk built-in, as a variable name).

## Mental model

```text
 loop                reads                               changes                 cadence (defaults)
 HPA                 metrics.k8s.io / custom / external  replicas                sync every 15 s; scale-down window 300 s
 KEDA                its scaler (queue, stream, cron...) replicas 0<->1 itself,  polling (here 5 s); cooldown before 0
                                                         1<->N through an HPA
 VPA                 usage history (metrics.k8s.io)      requests (and limits,   recommender and updater loops
                                                         keeping their ratio)
 in-place resize     you (or VPA)                        a running pod's         kubelet applies it; CPU without restart
                                                         resources
 Cluster Autoscaler  pending pods, node utilisation      node-group size         scan every 10 s; unneeded 10 min
 Karpenter           pending pods, NodePools             individual nodes        consolidation, drift, expiry, budgets
 chain: load -> metric pipeline -> HPA -> pending pods -> node autoscaler -> node boot -> image pull -> ready
```

## How it actually works

### HPA: the decision and the formula (measured and documentation)

The documentation gives the algorithm as `desiredReplicas = ceil(currentReplicas x currentMetricValue /
desiredMetricValue)`, skipping changes within a tolerance (10% by default), setting aside pods that are not yet
ready or have no metrics, and syncing every 15 seconds. Two identical Deployments (`web-default`, `web-fast`) ran
a server that burns 20 ms of CPU per request, with a 200m CPU request and an HPA targeting 50% utilisation; Fortio
sent each 25 requests per second (about 0.5 CPU) for 150 s:

| | Run 2 | Run 3 |
|---|---|---|
| First scale-up (the HPA's own utilisation) | 31 s: 65% on 1 replica, desired 2 = ceil(1 x 65/50) | 26 s: 127%, desired 3 = ceil(1 x 127/50) |
| Steady state (90 s to the end of the load) | web-default 5 replicas at 41%, web-fast 4 at 50% | web-default 4 at 50%, web-fast 5 at 41% |
| Back to 1 replica after the load stopped, 30 s window | 75 s | 75 s |
| Same, default 300 s window | 347 s | 326 s |

(An exploratory run caught the ramp later: 190% on one replica, desired 4.) Which Deployment settled at 5 and
which at 4 swapped between runs: both scale up identically, and the final count depended on where the ramp
happened to land, since both 4 and 5 replicas sit inside the tolerance band.

Reading it:

- **The first decision matched the formula** on the first sample with load. It arrived about 26 to 31 s after
  the load started: the metric pipeline (kubelet, metrics-server) and the 15 s sync period are the lag, before
  any pod even starts.
- **Steady state sat inside the tolerance**: around 50% for one Deployment, below it for the other, and no
  further changes, because a ratio within 10% of the target does not trigger scaling. Since Kubernetes 1.37 the
  tolerance can be set per HPA (`behavior.scaleUp.tolerance`, `behavior.scaleDown.tolerance`); the docs say the
  cluster-wide default of 10% is a controller-manager flag.
- **Scale-up is immediate, scale-down is not.** The defaults allow adding 100% or 4 pods per 15 s (whichever is
  more) with no stabilisation, but scale-down uses a 300 s window: the HPA takes the highest recommendation of
  the last five minutes. That is the measured gap: 75 s to return to 1 replica with a 30 s window,
  326 to 347 s with the default.

**When the HPA does not scale (measured).** The same HPA on a Deployment without a CPU request showed
`cpu: <unknown>/50%` and the condition `ScalingActive=False`, reason `FailedGetResourceMetric`, message *missing request for cpu in
container web* (in run 1, sampled earlier, the message was *did not receive metrics for targeted pods*). Utilisation is a percentage of the request; without a request
there is nothing to divide by. The usual list, in the order to check: `kubectl describe hpa` conditions
(`ScalingActive`, `AbleToScale`, `ScalingLimited` at maxReplicas), metrics-server or the metrics adapter
missing, no requests, the target within tolerance, and pods not ready (set aside by the algorithm).

### KEDA: scaling on a queue, from zero (measured)

KEDA 2.21.1 watched a Redis list with `listLength: 5` (target per replica), `activationListLength: 0`,
`minReplicaCount: 0`, `pollingInterval: 5` and `cooldownPeriod: 30`. Workers pop one job per second. Forty jobs
were pushed:

| | Run 2 | Run 3 |
|---|---|---|
| First worker (0 to 1, KEDA) | 4 s | 4 s |
| Peak workers | 7 | 6 |
| Queue empty | 17 s | 23 s |
| Back to 0 | 43 s | 50 s |

KEDA's documentation splits the work in two: the **activation** phase (0 to 1 and back) is KEDA's own decision,
taken when the metric is *greater than* the activation value; the **scaling** phase (1 to N) is a normal HPA that
KEDA creates (`keda-hpa-worker` here, with `minReplicas: 1`) and feeds through the external metrics API. So the
HPA rules above still apply between 1 and N, including the lag: in the exploratory run the HPA added a fifth
worker after the queue was already empty, because it acted on a metric sampled a few seconds earlier. Size
`listLength` to what one replica can drain per polling interval, and remember that a queue consumer scaled to
zero means the first message waits for a pod to start.

### Vertical: in-place resize and VPA (measured and documentation)

**In-place resize** (stable since Kubernetes 1.35) changes a running pod's resources through the `resize`
subresource. On a pod with `resizePolicy` `cpu: NotRequired` and `memory: RestartContainer`:

| Change | Result (runs 2 and 3) |
|---|---|
| CPU limit 200m to 600m | Applied in 0.19 s; restarts 0; `cpu.max` from `20000 100000` to `60000 100000` |
| Memory limit 128Mi to 192Mi | Applied after 30.6 to 30.7 s; **restarts 1** (event: *Container web resize requires restart*); `memory.max` 134217728 to 201326592 |
| 500 CPUs on a 32-CPU node | Refused: *node didn't have enough allocatable resources* |
| The same change through the main pod object | Refused: *pod updates may not change fields other than ...* |

**VPA** (1.8.1 through the chart) is an add-on, not part of Kubernetes: a recommender, an updater and an admission
webhook, reading metrics-server. A Deployment requesting 50m CPU but using about 0.5 CPU, under a VPA in
`InPlaceOrRecreate` mode (`minAllowed` 50m/32Mi, `maxAllowed` 1 CPU/256Mi):

| | Run 2 | Run 3 |
|---|---|---|
| First CPU recommendation above 200m | 96 s (442m) | 48 s (476m) |
| Applied to the running pod | 216 s | 163 s |
| Pod | Same name, restarts 0, event `InPlaceResizedByVPA` | Same |
| Pod resources after | requests 476m / 250Mi, limits **9520m / 2000Mi** | Same |

Three things worth saying in an interview, all visible above:

- **In place, no eviction.** The update mode's documentation says VPA tries in-place first and falls back to
  eviction; here the pod kept its name and restart count.
- **Limits move with requests.** The VPA README says it keeps the request-to-limit ratios of the original spec,
  so a 1:20 CPU ratio turned a 476m request into a 9520m limit, beyond `maxAllowed`, which bounds
  only the recommendation. Set `controlledValues: RequestsOnly` or sensible ratios if that matters.
- **Floors exist.** The memory recommendation went straight to 250Mi although the server used far less: the
  recommender's `--pod-recommendation-min-memory-mb` defaults to 250 (and CPU to 25 millicores).

**HPA and VPA on the same metric fight**: HPA adds replicas because utilisation (usage over request) is high, VPA
raises the request, utilisation falls, HPA removes replicas. Use VPA for requests (or in `Off` mode for advice)
and HPA on a different signal, such as requests per second or queue depth.

### Node autoscaling: Cluster Autoscaler and Karpenter (documentation)

Both are sponsored by SIG Autoscaling; both add nodes for unschedulable pods and remove underused ones. The
Kubernetes node-autoscaling page describes the difference:

| | Cluster Autoscaler | Karpenter |
|---|---|---|
| Unit | Pre-configured node groups (cloud VM groups) | Individual machines chosen from NodePool constraints |
| Provisioning | Picks a group (expanders), resizes it | Chooses instance types for the pending pods (auto-provisioning) |
| Scale-down | Node unneeded (requests below 50% of allocatable, pods movable) for 10 min | Consolidation: `WhenEmptyOrUnderutilized` by default, `consolidateAfter` |
| Lifecycle | Autoscaling only | Also drift (spec changes), expiry, repair, upgrades through replacement |
| Rate limits | Flags | NodePool disruption budgets (default `nodes: 10%`) |
| Blockers | Restrictive PDBs, unmanaged pods, local storage, kube-system pods without PDB, `safe-to-evict: "false"` | PDBs and `karpenter.sh/do-not-disrupt`, which can block drains indefinitely without `terminationGracePeriod` |

"When the default flips": with heterogeneous workloads (many shapes, spot and on-demand, GPUs), many node groups
become hard to manage and Karpenter's per-pod instance selection wins; with a few homogeneous groups, a provider
without a Karpenter integration, or a requirement to keep node groups as the unit of change, Cluster Autoscaler
stays simpler. Managed offerings increasingly make the choice for you (for example, EKS Auto Mode manages nodes
and autoscaling with Karpenter underneath; see [D5](../04-cloud/05-eks.md)).

**The end-to-end lag (inferred).** Load to new capacity is the sum of the chain: metrics (tens of seconds, as
measured), HPA decision, scheduling failure, node autoscaler scan (10 s for Cluster Autoscaler), machine boot and
join (typically a minute or more on cloud VMs), image pull, readiness. Minutes, not seconds: keep headroom with
lower utilisation targets, over-provisioning pods at negative priority, or scheduled scaling for known peaks.
The Cluster Autoscaler FAQ's own section on HPA plus CA timing describes older HPA defaults (30 s checks, a 3
minute back-off), so read it for the structure, not the numbers.

## Hands-on

```bash
bash labs/08-autoscaling/run-c22.sh   # about 25 to 30 minutes; Docker, kind, kubectl, helm; KEEP=1 keeps c22
```

Exercises:

1. Add `behavior.scaleUp.tolerance: 0.02` to `web-default` and repeat the load. Does the steady state change?
2. Set `activationListLength: "10"` and push 8 jobs. What happens, and why?
3. Put an HPA on `vpa-demo` targeting CPU utilisation and leave the VPA in place. Watch both for ten minutes.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| `<unknown>/50%`, `FailedGetResourceMetric` | No CPU request, or no metrics pipeline | Set requests; install metrics-server or the adapter |
| HPA at maxReplicas, latency still high | `ScalingLimited`; or the bottleneck is downstream | Raise the cap or fix the dependency |
| Replicas stay high long after a spike | 300 s scale-down window | Shorter window or policies, if flapping is acceptable |
| Replicas flap | Window too short, noisy metric | Longer window, rate policies, smoother metric |
| First messages wait after idle | Scaled to zero; pod start latency | `minReplicaCount: 1` for latency-sensitive consumers |
| HPA and VPA oscillate | Both acting on CPU | HPA on another signal, VPA for requests only |
| Pods pending for minutes during a spike | Node provisioning chain | Headroom, over-provisioning, faster images |
| Nodes never scale down | PDBs, `safe-to-evict: "false"`, `do-not-disrupt`, unmanaged pods | Fix PDBs; allow eviction where safe |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| HPA on CPU | Built in, simple | CPU is a lagging, indirect signal for many services |
| HPA on requests per second or latency | Closer to demand | Needs a custom metrics adapter (Prometheus adapter, KEDA) |
| KEDA | Event sources, scale to zero | Another controller; zero means cold starts |
| VPA | Right-sized requests | Add-on; limits move too; conflicts with CPU-based HPA |
| Cluster Autoscaler | Mature, node-group model | Group sprawl for many shapes; slower consolidation |
| Karpenter | Per-pod instance choice, lifecycle | Provider integrations vary; disruption needs budgets |

## Production and senior notes

- **Scale on the signal closest to demand** (requests, queue depth) and keep CPU as a safety net.
- **Budget the whole chain**: if nodes take three minutes, the HPA must act before saturation, not at it.
- **Requests are the API of autoscaling**: HPA utilisation, VPA recommendations, Cluster Autoscaler's 50% rule
  and bin-packing all read requests, so wrong requests break every loop at once.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "HPA scales down as fast as it scales up." | Default scale-down waited about five minutes; a 30 s window took 75 s (measured). |
| "KEDA replaces the HPA." | KEDA handles 0 and 1 and creates an HPA for 1 to N (measured). |
| "maxAllowed caps what VPA sets." | It capped the recommendation; limits were scaled by the original ratio (measured). |
| "Changing resources means restarting the pod." | CPU changed in place without a restart (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> Each autoscaler is a control loop with its own input and delay. HPA computes ceil of current replicas times
> current over target metric, within a 10% tolerance, every 15 seconds; scale-up is immediate, scale-down takes
> the highest recommendation of the last five minutes. In a lab the first decision matched the formula exactly,
> and the default took about five minutes to scale back down while a 30-second window took under a minute. KEDA
> does zero to one itself and hands one to N to an HPA it creates, which is how I scale consumers on queue depth.
> VPA sets requests, in place on recent Kubernetes, and keeps limit ratios. Node autoscaling adds minutes on top,
> so I keep headroom.

### Fundamental

**Q1. Why does an HPA show `<unknown>`?** No metrics for the target: usually no CPU request (utilisation needs
one) or no metrics-server; the `ScalingActive` condition says which.

### Senior

**Q2. HPA formula and stabilisation?** `ceil(current x metric / target)`, skipped within tolerance; scale-down
uses the maximum recommendation over the stabilisation window (300 s by default), scale-up has none by default.

**Q3. How do you scale on queue depth?** KEDA (or an external metric through an adapter): target items per replica,
activation threshold for zero to one, cooldown before zero, and alerts on queue age, not only length.

**Q4. Karpenter or Cluster Autoscaler?** Karpenter for heterogeneous capacity and node lifecycle (consolidation,
drift, expiry); Cluster Autoscaler for a few homogeneous node groups or providers without Karpenter support.

### Staff

**Q5. Black Friday in two weeks. What do you change?** Pre-scale with schedules, lower utilisation targets to buy
headroom, over-provisioning pods to keep warm nodes, verify quotas and instance availability, test the chain
end to end under load, and set disruption budgets so consolidation does not fight the peak.

## One-screen cheat sheet

| | |
|---|---|
| HPA formula | `ceil(current x metric/target)`; tolerance 10% (per-HPA since 1.37); sync 15 s |
| HPA defaults | up: +100% or +4 pods per 15 s, no window; down: 300 s window |
| Lab | first decision 26 to 31 s after load, matched the formula; down: 30 s window 75 s, default 326 to 347 s |
| No request | `<unknown>`, `FailedGetResourceMetric` |
| KEDA | activation 0<->1 by KEDA (> activation value); 1<->N by its HPA; cooldown before 0 |
| In-place resize | `--subresource resize`; CPU no restart; memory per `resizePolicy` |
| VPA | Off, Initial, Recreate, InPlaceOrRecreate; keeps limit ratio; min memory 250 MB |
| Nodes | CA: groups, 10 s scan, 50%/10 min; Karpenter: NodePools, consolidation, budgets 10% |

## Self-check

1. The HPA sees 190% of a 50% target on one replica. What does it ask for?
2. Why did the default HPA keep five replicas for five minutes after the load stopped?
3. What does KEDA do itself, and what does it leave to the HPA?

<details markdown="1"><summary>Answers</summary>

1. `ceil(1 x 190/50) = 4` replicas.
2. The 300 s scale-down stabilisation window keeps the highest recommendation of the last five minutes.
3. KEDA activates from zero and deactivates to zero; between one and N, the HPA it created scales on KEDA's metric.

</details>

## Sources

- Kubernetes docs: Horizontal Pod Autoscaling (algorithm, tolerance, behavior defaults).
  <https://kubernetes.io/docs/concepts/workloads/autoscaling/horizontal-pod-autoscale/>; HPA walkthrough.
  <https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale-walkthrough/>
- Kubernetes docs: Vertical Pod Autoscaling (update modes).
  <https://kubernetes.io/docs/concepts/workloads/autoscaling/vertical-pod-autoscale/>; Resize CPU and memory
  resources assigned to containers. <https://kubernetes.io/docs/tasks/configure-pod-container/resize-container-resources/>;
  Node autoscaling. <https://kubernetes.io/docs/concepts/cluster-administration/node-autoscaling/>
- VPA 1.8.1 docs: README, features (InPlaceOrRecreate), recommender flags.
  <https://github.com/kubernetes/autoscaler/tree/master/vertical-pod-autoscaler>
- KEDA docs: Scaling deployments (activation and scaling phases). <https://keda.sh/docs/latest/concepts/scaling-deployments/>;
  Redis Lists scaler. <https://keda.sh/docs/latest/scalers/redis-lists/>
- Cluster Autoscaler FAQ. <https://github.com/kubernetes/autoscaler/blob/master/cluster-autoscaler/FAQ.md>;
  Karpenter docs: Disruption. <https://karpenter.sh/docs/concepts/disruption/>
- Handbook lab: `labs/08-autoscaling/run-c22.sh` (metrics-server 0.9.0, KEDA 2.21.1, VPA 1.8.1, kind with Kubernetes
  1.37.0; 2026-12-02).
