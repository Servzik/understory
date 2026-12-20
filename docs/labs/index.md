# Labs

Lab scripts and manifests live in the `labs/` folder at the repository root, one folder per lab.
The pages in this section show each lab's instructions; the same text is the `README.md` inside the
lab folder.

## Before you start

- Cluster labs need Docker and `kind` on Linux, macOS or WSL2. Scripts are bash.
- Labs marked "static" need no container runtime and run on any OS.
- `LABS.md` at the repository root records, for every lab, whether it was actually run, on which date
  and with which tool versions. Treat a lab marked **untested** as a careful draft: commands were
  checked against documentation and `--help`, but nobody has watched them succeed end to end.

## Every lab has

Goal, prerequisites, a setup script, numbered steps with expected output, verification commands,
"break it" exercises (inject a fault, diagnose it, fix it), teardown, and a "what you should now be
able to explain" list.

## Available labs

| Lab | Needs | Page |
|---|---|---|
| Networking fundamentals: routing, ARP and NAT in namespaces | Docker only | [Lab page](networking-fundamentals.md) |
| Life of a request: trace one request hop by hop | Docker, kind | [Lab page](life-of-a-request.md) |
| Supply chain: Checkov, Kyverno, Syft, Grype, Cosign, signed-image admission | Static part: nothing. Cluster part: Docker, kind | [Lab page](supply-chain.md) |
| Troubleshooting: fifteen broken-cluster scenarios, symptom to fix | Docker, kind | [Lab page](troubleshooting.md) |
| SLOs, burn-rate alerts and Prometheus: error budgets, histogram SLIs, multi-window burn-rate rules replayed over seven days, promtool tests; Prometheus internals (memory per series, churn, staleness, Pushgateway, limits, restarts, compaction); PromQL behaviour on exact data and native histograms; Grafana dashboards as code (provisioning, change detection, query load, interval variables, sprawl) | Docker | [Lab page](slo-burn-rate.md) |
| Telemetry stack: W3C trace propagation, an OpenTelemetry Collector pipeline, head versus tail sampling, span metrics, tail sampling across gateways with and without trace-ID load balancing; logs in Loki and Elasticsearch (storage, queries, cardinality limits) and a log pipeline through an outage and a crash; an LLM server's cold start and scaling signals (H16) and its SLIs and SLO compliance from Prometheus (H17) on a real GPU; GPU signals from DCGM Exporter under six workloads (H18) | Docker (H16 to H18: NVIDIA GPU) | [Lab page](telemetry-stack.md) |
| Load and chaos: open versus closed load and coordinated omission, the knee of a latency curve against M/M/4, Little's law, a CPU limit with two GOMAXPROCS settings, a capacity forecast; timeouts, a retry storm and a metastable failure under six policies (backoff, budget, circuit breaker, load shedding), overload with and without shedding | Docker | [Lab page](load-and-chaos.md) |
| Cloud without an account (D1 to D10): VPC, connectivity, IAM, accounts, EKS, load balancers, DNS and edge, storage, databases and a two-Region warm standby planned with the AWS provider and dummy credentials, with what plan does and does not check; Linux, HAProxy, BIND, LocalStack and PostgreSQL analogues; arithmetic from published limits | Docker | [Lab page](cloud.md) |
| Disaster recovery with PostgreSQL: replication lag as RPO, failover after a disconnect, split brain and fail-back with pg_rewind, synchronous replication's cost and guarantee, point-in-time recovery and the RPO of a restore from the WAL archive; connection cost, max_connections and PgBouncer, pool size against throughput, Patroni switchover, fencing under three kinds of isolation (asynchronous and synchronous_mode) and a crash | Docker | [Lab page](disaster-recovery.md) |
| System design (K0, K1): a back-of-the-envelope helper checked against published arithmetic (Google's NALSD example, A18, D10); a tenant onboarding bundle on kind tested from the tenants' side, with an admission policy guarding it; write conflicts and a duplicate charge across two PostgreSQL "Regions"; a CI runner fleet simulated over a working day; a metrics platform's scrape limits and remote write through a store outage; a compromised dependency found from SBOMs and blocked at admission; a shared GPU cluster's quotas, gangs and placement simulated; backfilling a live table with a replica; long-lived connections through a scale-out; rate limits across gateway replicas and a counter outage; Alertmanager high availability and its misconfigurations | Python 3; Docker (and kind for K1) | [Lab page](system-design.md) |
| Coding rounds (Part L): Bash, Python and Go solutions with tests, Go's race detector in a container | bash, Python 3, Go; Docker optional | [Lab page](coding.md) |
| Platform engineering (Part J): a golden-path template checked against Part F's guardrails | Python 3 (repo .venv), Kyverno CLI, Docker | [Lab page](platform.md) |
| Terraform: graph, plan, drift, unknowns, count and for_each, lock file, plugins; state, locking, killed applies, secrets, moved, import, removed, recovery | Docker | [Lab page](terraform.md) |
| GitOps and release safety: Argo CD and Flux reconciliation, drift, prune, waves and hooks, ApplicationSet promotion; merge skew, feature flags, rollouts and rollback, DORA metrics; PostgreSQL migrations: lock queueing, rewrites, concurrent indexes, expand and contract | Docker, kind | [Lab page](gitops.md) |
| A real GPU (H1, H2, H8 to H10, H13 to H15): device and PCIe bandwidth, tensor cores, the roofline from matrix-vector to matrix-matrix, a decode simulation against its bandwidth bound; how a container gets the GPU (CDI spec, runtime, eight launch variants) and CUDA runtime/driver compatibility with the driver's own errors; cloud GPU prices fetched live, cost per million tokens and spot break-even computed; data starvation, checkpoint cost and all-reduce traffic; throttle reasons under load, a straggler, a PDB-guarded drain; training and inference sharing one GPU; vLLM serving a small LLM: start-up, KV cache, TTFT, batching, metrics; KV-cache sizing checked, TTFT against request rate, KV exhaustion, FP8 | NVIDIA GPU, Docker with `--gpus` | [Lab page](gpu.md) |
| GPUs in Kubernetes (H3 to H7): the handbook's device plugin makes a real GPU schedulable on kind; capacity, allocatable, Allocate, no overcommit, unhealthy devices, plugin removal, API validation of GPU requests; KWOK fake GPU nodes for taints, fragmentation and product labels; Dynamic Resource Allocation: claims, CEL selectors, NUMA constraints, prioritized lists, sharing, partitions, consumable capacity, extended-resource mapping, no preemption, device taints, and the example DRA driver on a real node; time-slicing one real GPU between processes and pods: throughput, memory, faults, replicas; bin-packing against spread, the gang deadlock and native gang scheduling, rack-constrained placement; a mock device plugin without a GPU and a 1,024-GPU KWOK fleet | Docker Desktop with GPU support (WSL 2), kind | [Lab page](simulated-gpu.md) |
| Kueue (H11, H12): queues and quotas for GPU teams on KWOK nodes: admission, borrowing, reclaim, priority preemption, whole-job admission against the H6 deadlock, waitForPodsReady; Volcano's gang against Kueue's, fair sharing by weight, showback from queue usage | Docker, kind | [Lab page](kueue.md) |
| Network fabric (I1 onwards): a leaf-spine fabric of FRR routers in Docker with eBGP and ECMP, shaped links; capacity across and within a leaf, per-flow ECMP, a spine's data plane failing against its control plane hanging, a leaf failure; BGP convergence with and without BFD, a graceful-shutdown drain, a more-specific hijack stopped by prefix lists; OSPF with announced and silent failures, BFD, flooding scope, layer-3 against layer-4 ECMP hashing, an elephant flow and its mice, hash polarisation simulated; a tenant subnet over VXLAN with BGP EVPN: flood lists and MACs from BGP, what the spines see, the 50-byte MTU cost, a MAC moving between racks; IPVS with Maglev hashing: spread, NAT against direct server return, connections surviving a move between balancers; DNS with CoreDNS: TTLs and change visibility, authoritative outages, serve-stale, negative caching; anycast PoPs: flow split, a withdrawal resetting connections, a dead service behind a live route; network trust against mTLS identity: foreign CA, wrong identity, stolen key, expiring certificate; a stateful firewall's table under abandoned connections; OWASP CRS at three paranoia levels and in detection mode; a ring step colliding on ECMP, incast with drop-tail, fq_codel and ECN; five injected faults diagnosed layer by layer | Docker | [Lab page](network-fabric.md) |
| Distributed systems (A19): a lock in etcd whose holder is frozen and wakes up, with and without a fencing token; false alarms against detection time; TCP and queue backpressure | Docker only | [Lab page](distributed-systems.md) |

The full list of planned labs is in `CONTENT_PLAN.md`.
