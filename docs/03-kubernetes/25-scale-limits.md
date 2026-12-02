# C25 Scale limits and large clusters

**Reading time:** 25 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [C4](04-api-server.md) (API server, watch cache, APF), [C5](05-etcd.md) (etcd, compaction,
quota), [C6](06-scheduler.md), [C7](07-controllers.md) (client-side rate limits, work queues), [C12](12-services.md)
(EndpointSlices).

**Progress**

- [ ] I can quote the documented limits and say why they are an envelope, not a guarantee
- [ ] I can say what grows with nodes, with pods and with objects, and what breaks first
- [ ] I can find and tune the client-side limits that throttle controllers
- [ ] I can say what makes LIST expensive and how clients should read large collections
- [ ] I can decide when to split into more clusters

## Why this exists

"What limits a cluster to 5,000 nodes? What do you tune at 1,000 nodes? When do you shard?" These questions have
documented answers and a lot of folklore. This chapter measures the control plane side on a laptop with KWOK,
which registers fake nodes and pods that a real API server, etcd, scheduler and controller manager handle as if
they were real (no kubelets, containers or networking). Lab: `labs/05-kubernetes-internals/run-c25.sh`,
2026-12-02, runs 7 to 9 passed on fresh clusters (runs 1 to 6 exposed lab bugs, each fixed: a lagging API server
metric used to count pods, ReplicaSet status that lagged under throttling, a wait that covered one DaemonSet of
two, and a sampling race in the report).

## Mental model

```text
 documented envelope   <=5,000 nodes, <=110 pods/node, <=150,000 pods, <=300,000 containers (Kubernetes 1.37 docs)
                       SIG Scalability: per-resource thresholds; "NOT hard limits"; smaller for smaller clusters
 grows with nodes      heartbeats (Lease + status writes), DaemonSet pods, kube-proxy/CNI watchers, endpoints fan-out
 grows with pods       etcd size, watch cache memory, LIST size, EndpointSlices, scheduler work
 throttles first       client-side QPS/burst of controllers and scheduler, APF seats, etcd write latency
 SLOs to watch         mutating calls p99 <= 1 s; single-object reads p99 <= 1 s; LIST p99 <= 30 s; pod startup p99 <= 5 s
```

## How it actually works

### The documented limits (documentation)

The Kubernetes 1.37 docs say the project is designed for configurations with no more than 5,000 nodes, 110 pods per
node, 150,000 pods and 300,000 containers. SIG Scalability's thresholds document adds per-resource numbers (for
example 10,000 namespaces, 3,000 pods per namespace, 10,000 Services, 250 endpoints per Service, 1.5 MB per object,
and 150,000 objects of one type in etcd) and stresses that the dimensions interact: the supported region is an
"envelope" that shrinks along one dimension as you grow along another, and crossing a threshold degrades
performance rather than failing outright. Its SLOs are what "works" means: p99 latency of mutating API calls and
single-object reads within 1 s, of LIST within 30 s, and of stateless pod startup within 5 s (excluding image
pulls).

### What nodes cost the control plane (measured)

| | Baseline (one real node) | With 500 KWOK nodes |
|---|---|---|
| Creating the nodes | | 2 s for one `kubectl apply` of 500 Node objects |
| Pods in the cluster | 10 | **1,010**: 501 `kube-proxy` and 501 `kindnet` DaemonSet pods |
| etcd revisions per minute at idle | 83 to 86 | **4,604 to 4,634** |
| etcd database | 1 MiB | 32 MiB |
| kube-apiserver working set | 251 to 258 MiB | 469 to 470 MiB |
| etcd working set | 40 to 42 MiB | 76 MiB |

(Runs 7 and 8. The first development run measured 9,113 revisions a minute, taken while the DaemonSet pods were
still being created.)

The Leases documentation says every kubelet heartbeat is an update to the node's Lease object, and nodes also
update their status periodically (KWOK does both for its fake nodes), so idle write load grows with node count: 83 to 86 etcd revisions a minute became about 4,600 with 500 fake nodes. Every DaemonSet adds one pod per node
(the lab's `kube-proxy` and `kindnet` tolerate every taint, so they landed on the fake nodes too: 1,000 extra pods
from two DaemonSets). At 5,000 nodes, ten DaemonSets are 50,000 pods before a single application.

### Who is throttling pod creation? (measured)

One Deployment scaled from 0 to 3,000 replicas on the 500 fake nodes, twice:

| kube-controller-manager | All 3,000 created | All Running | Bottleneck |
|---|---|---|---|
| Default client limits (QPS 20, burst 30) | 149 to 150 s (about 20/s) | 149 to 150 s | **The controller manager's own client**: 3,000 creates at 20 per second |
| `--kube-api-qps=200 --kube-api-burst=400` | 14 s (about 214/s) | **59 s** (about 50/s) | **The scheduler**: one binding per pod at its default 50 QPS |

The API server, etcd and the scheduler had capacity to spare in the first run; the controller's client-side rate
limiter (client-go's token bucket, configured by `--kube-api-qps` and `--kube-api-burst`, defaults 20 and 30 per
the kube-controller-manager reference) set the pace. Raising it moved the bottleneck to the next client in the
chain, the scheduler (`--kube-api-qps` default 50 in its reference, set through its configuration file in current
releases). Two side effects matter in operations:

- **Status lags under throttling.** The ReplicaSet and Deployment status fields are written by the same throttled
  client, so in the first version of this lab the ReplicaSet reported 0 replicas for more than 30 s while pods
  were being created. Dashboards built on workload status lag exactly when you are watching them.
- **Raising client limits moves load to the API server and etcd.** Do it with API Priority and Fairness in place
  (C4) and watch etcd latency, or one controller's burst becomes everyone's latency.

### What objects cost (measured)

| State (runs 7 and 8) | etcd revision | etcd db (in use) | kube-apiserver | etcd | kube-scheduler |
|---|---|---|---|---|---|
| Baseline | about 600 | 1 MiB | 251 to 258 MiB | 40 to 42 MiB | 23 MiB |
| + 500 nodes and their DaemonSet pods | about 11,100 | 32 MiB | 469 to 470 MiB | 76 MiB | 56 to 58 MiB |
| + 3,000 pods | about 36,600 | 74 to 77 MiB | 667 to 673 MiB | 72 to 73 MiB | 113 MiB |
| Scaled to 0 and back to 3,000 | about 77,400 | 141 to 146 MiB (116 to 117 in use) | 748 to 754 MiB | 90 MiB | 202 to 208 MiB |

The same 3,000 pods, deleted and created again, almost doubled the database: the old revisions stayed until
compaction, and the gap between size and size in use is space that only defragmentation returns.

etcd's database grew with every write, not only every object: revisions are history until compaction, which the
API server triggers periodically, and `dbSize` only shrinks after defragmentation (C5). etcd's own documentation
sets a default backend quota of 2 GiB, suggests 8 GiB as the maximum for normal environments, and limits a request
to 1.5 MiB by default; the Kubernetes large-cluster page suggests moving Events to their own etcd for large
clusters, since they are high-churn and low-value.

### What a LIST costs (measured)

With 4,010 pods (including the DaemonSets' pods), from a client on the same machine:

| Request | Time | Response |
|---|---|---|
| `GET /api/v1/pods` (all, JSON) | 3.10 to 3.13 s | 18 MB |
| `GET /api/v1/pods?limit=500` (first page) | 0.67 to 0.68 s | 3.4 MB |
| `GET /api/v1/pods?resourceVersion=0` | 3.10 to 3.13 s | 18 MB |
| `GET` one pod | 0.10 to 0.14 s | 3 KB |
| `kubectl get pods -A` (server-side table, chunks of 500) | 0.54 to 0.56 s | |

Timings are end to end from a Windows client through kind's port mapping, so most of each full LIST is
serialisation and transfer; the full list and the `resourceVersion=0` list took the same time here.

A full LIST is proportional to the collection: serialising and sending every object (here about 4.5 KB per pod in
JSON) costs the API server CPU and memory and the client time, and 1,000 clients doing it after a restart is how
API servers fall over. Practices that follow: informers (one LIST, then watches) instead of polling; `limit` and
`continue` for large reads; label and field selectors (which still make the server read the collection, but send
less); server-side tables for humans (`kubectl get` asks for them, which is why it was faster here than the raw
JSON list); and APF so a LIST storm cannot starve writes.

### Services at scale (measured)

One Service selecting 3,000 pods produced **30 EndpointSlices** (100 endpoints each by default), while the
legacy `Endpoints` object stopped at **1,000 addresses** with the annotation
`endpoints.kubernetes.io/over-capacity: truncated`. With EndpointSlices a pod change rewrites one slice, not one
object with every endpoint, and every kube-proxy (one per node) receives only that slice: at 5,000 nodes, the
watch fan-out of each change is what makes large Services expensive, which is why the thresholds cap endpoints
per Service at 250 for the tested envelope.

### What to tune, and when to split (practice, from the measurements and docs)

| At around | Look at |
|---|---|
| Hundreds of nodes | Control plane sizing (vertical first, per the docs), etcd on fast disks, Events in their own etcd, APF, addon limits (the docs warn addons sized for small clusters get OOM-killed) |
| Thousands of pods churning | Controller and scheduler client QPS/burst, scheduler throughput, `percentageOfNodesToScore`, work queue depth metrics |
| Large Services | EndpointSlices only; topology-aware routing; fewer, smaller Services |
| Many clients | Informers instead of polling, pagination, APF per tenant, watch cache sizing |
| Any of: blast radius, upgrade risk, tenant isolation, regional failure | More clusters, long before the numeric limits |

Most organisations split well below 5,000 nodes: one control plane is one failure domain, one upgrade unit and one
API that every team's controller shares. The usual drivers are blast radius and team or region boundaries;
the numeric envelope is the backstop.

## Hands-on

```bash
bash labs/05-kubernetes-internals/run-c25.sh   # about 12 minutes; Docker, kind, kubectl; KEEP=1 keeps c25
```

Exercises:

1. Raise the scheduler's client limits through a `KubeSchedulerConfiguration` and repeat Part 4. What is the next bottleneck?
2. Create 20,000 ConfigMaps of 10 KB and watch `dbSize`, API server memory and the time of a ConfigMap LIST.
3. Scale to 1,500 nodes and measure idle etcd writes per minute again. Is it linear?

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Rollouts of big Deployments crawl, API server idle | Controller client QPS/burst | Raise `--kube-api-qps/burst` with APF in place |
| Pods created fast, Pending long | Scheduler throughput or client limits | Scheduler config, fewer constraints, `percentageOfNodesToScore` |
| API server OOM after a restart | LIST storm from clients without informers | Informers, pagination, APF, more API server memory |
| etcd `mvcc: database space exceeded` | Backend quota reached (history or big objects) | Compaction, defragmentation, quota, Events elsewhere |
| Write latency grows with node count | Heartbeats and DaemonSets scale with nodes | Fewer DaemonSets, bigger nodes, split clusters |
| Service with thousands of pods slows kube-proxy | Endpoint fan-out | EndpointSlices, topology-aware routing, smaller Services |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| One big cluster | Bin-packing, one API, fewer upgrades | Blast radius, shared control plane limits |
| Many smaller clusters | Isolation, independent upgrades, regional failure domains | Fleet tooling, multi-cluster networking (C17) |
| Bigger nodes | Fewer heartbeats and DaemonSet pods | Bigger failure unit; 110 pods/node cap |
| Raising client limits | Faster controllers | More load on API server and etcd |

## Production and senior notes

- **Measure your own envelope**: the official numbers come from SIG Scalability's test setup; your CRDs,
  controllers and webhooks change it.
- **Watch the SLO metrics**: `apiserver_request_duration_seconds` by verb and resource, etcd request latency,
  APF rejections, scheduler and work queue metrics.
- **Count per node**: DaemonSets, sidecars and watchers multiply by the node count.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "5,000 nodes is a hard limit." | A tested envelope; thresholds interact and degrade gradually (SIG Scalability). |
| "Slow pod creation means the API server is overloaded." | The controller manager's own 20 QPS limit set the pace (measured). |
| "Fake nodes are free." | 500 KWOK nodes multiplied idle etcd writes about 55 times and added 1,000 DaemonSet pods (measured). |
| "The Endpoints object lists all endpoints." | It stopped at 1,000 with an over-capacity annotation (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> The docs give an envelope: 5,000 nodes, 110 pods per node, 150,000 pods, and SIG Scalability's SLOs define what
> working means. Nodes cost heartbeats and DaemonSet pods: in a KWOK lab 500 fake nodes multiplied idle etcd writes
> and added a thousand DaemonSet pods. Pods and objects cost etcd size, watch cache memory and LIST time. The first
> bottleneck is often client-side: creating 3,000 pods took 150 seconds because the controller manager is limited
> to 20 requests a second; raising that moved the bottleneck to the scheduler at 50. I tune clients with APF in
> place, use informers and pagination, EndpointSlices, Events in their own etcd, and split clusters for blast radius
> long before the numeric limits.

### Fundamental

**Q1. What are the documented limits?** 5,000 nodes, 110 pods per node, 150,000 pods, 300,000 containers, as an
envelope rather than independent limits.

### Senior

**Q2. A 3,000-replica rollout takes minutes and the API server is idle. Why?** Client-side rate limits in the
controller manager (QPS 20, burst 30 by default); measured at about 20 pods a second.

**Q3. Why are full LISTs dangerous?** Cost proportional to the collection, on server and client; many clients
listing at once after a restart can exhaust API server memory; use informers, pagination and APF.

### Staff

**Q4. When do you split a cluster?** When blast radius, upgrade risk, tenancy or regional failure domains demand it,
usually long before the numeric limits; plan multi-cluster networking, identity and fleet tooling first.

## One-screen cheat sheet

| | |
|---|---|
| Envelope | 5,000 nodes · 110 pods/node · 150,000 pods · 300,000 containers |
| SLOs | mutating and single reads p99 <= 1 s; LIST <= 30 s; pod startup <= 5 s |
| Client limits | controller manager QPS 20/burst 30; scheduler 50/100 |
| Lab | 3,000 pods: 149 to 150 s default, 14 s created at QPS 200 but 59 s Running (scheduler) |
| Nodes cost | heartbeat writes (83 to 86 -> about 4,600 revisions/min for 500 nodes), DaemonSet pods per node |
| etcd | 2 GiB default quota, 8 GiB suggested max, 1.5 MiB per request; Events in their own etcd |
| Services | EndpointSlices of 100; legacy Endpoints truncated at 1,000 |

## Self-check

1. Why did raising the controller manager's QPS not make pods Running 10 times faster?
2. What multiplies with node count even when no application runs?

<details markdown="1"><summary>Answers</summary>

1. The scheduler binds each pod with its own client, limited to 50 QPS by default; it became the bottleneck.
2. Heartbeat writes (Leases and node status) and DaemonSet pods.

</details>

## Sources

- Kubernetes docs: Considerations for large clusters. <https://kubernetes.io/docs/setup/best-practices/cluster-large/>;
  kube-controller-manager and kube-scheduler references (client QPS and burst defaults).
  <https://kubernetes.io/docs/reference/command-line-tools-reference/kube-controller-manager/>
- SIG Scalability: thresholds and SLOs.
  <https://github.com/kubernetes/community/blob/master/sig-scalability/configs-and-limits/thresholds.md>;
  <https://github.com/kubernetes/community/blob/master/sig-scalability/slos/slos.md>
- etcd docs (v3.6): System limits (request size, storage quota). <https://etcd.io/docs/v3.6/dev-guide/limit/>
- KWOK docs: In-cluster installation. <https://kwok.sigs.k8s.io/docs/user/kwok-in-cluster/>
- Handbook lab: `labs/05-kubernetes-internals/run-c25.sh` (KWOK v0.8.0, kind with Kubernetes 1.37.0; 2026-12-02).
