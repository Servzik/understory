# System design prompts

Thirty prompts for infrastructure roles, three for each Part K design (K1 to K10), each linked to the chapter that
works it. Each gives the prompt as an interviewer would say it, then how to run it with [K0](../11-system-design/00-method-and-rubric.md)'s structure: what
to clarify, the numbers that decide the design, the crux, a strong outline, the failure analysis and follow-ups. These
are outlines to practise against, not model answers. The Part K chapters work several of them through in full as they
are written. Numbers in the prompts are interview assumptions, not facts about any company. Statements about
technologies link to the chapter that sources or measures them.

Practise with a 45-minute timer, aloud, then score yourself with K0's rubric.

---

## Multi-tenant Kubernetes platform (K1)

### SD-01 "Design an internal Kubernetes platform for 200 product teams."

`Platform, SRE · staff · multi-tenancy`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** What teams run (stateless services, batch, stateful?), how isolated they must be (one company or
regulated tenants), who owns clusters, self-service or tickets, which clouds and Regions.

**Numbers that decide.** Services and pods per team, peak pods in total, rate of deploys a day. These set whether one
cluster per Region is enough or clusters must be split, and how hard the API server and etcd are driven
([C4](../03-kubernetes/04-api-server.md), [C5](../03-kubernetes/05-etcd.md)).

**The crux.** The tenancy model: namespaces in shared clusters against cluster per team. Then the upgrade path for the
platform itself.

**Strong outline.** Shared clusters per environment and Region, namespace per team, with RBAC, quotas and limit
ranges, NetworkPolicy default deny and Pod Security admission ([C19](../03-kubernetes/19-rbac-identity.md),
[C20](../03-kubernetes/20-pod-security-secrets.md), [C9](../03-kubernetes/09-resources.md)). Onboarding through
GitOps templates ([E8](../05-iac-cicd-gitops/08-gitops-argocd-flux.md)). Dedicated clusters only for tenants that need
hard isolation. Platform SLOs measured from the tenants' side.

**Failure analysis.** A noisy neighbour (quotas, priority classes), a bad platform change (staged cluster upgrades,
canary clusters), losing the control plane (running pods keep running; deploys stop), a zone loss (spread
constraints, headroom), a tenant deleting shared resources (RBAC, admission policy).

**Follow-ups.** *When do you give a team its own cluster?* Compliance, very different scaling, or blast-radius needs.
*How do you upgrade 30 clusters?* Waves, with automated checks between them ([C23](../03-kubernetes/23-cluster-operations.md)).

**Worked in full:** [K1](../11-system-design/01-multi-tenant-kubernetes.md), with a lab that tests the tenant bundle from the tenants' side.

</details>

### SD-02 "Two tenants share a cluster and one keeps starving the other. Redesign the isolation."

`Platform · senior · multi-tenancy`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** What is being starved: CPU, memory, the API server, network, node disk, IPs?

**Numbers that decide.** Requests against limits per tenant, node utilisation, API request rates by user.

**The crux.** Turning shared capacity into guaranteed shares without wasting it.

**Strong outline.** ResourceQuota and LimitRange per namespace, requests sized from real use, and QoS classes
([C9](../03-kubernetes/09-resources.md)). Priority and preemption for critical workloads. API Priority and Fairness for
API-server load ([C4](../03-kubernetes/04-api-server.md)). Dedicated node pools with taints for heavy tenants
([C6](../03-kubernetes/06-scheduler.md)). Per-tenant dashboards so each team sees its own use.

**Failure analysis.** CPU limits that throttle at low average use ([A2](../01-foundations/02-cpu-scheduling.md)),
memory overcommit and OOM kills ([A3](../01-foundations/03-memory.md)), eviction under node pressure.

**Follow-ups.** *Limits or no limits on CPU?* Trade-off between isolation and throttling; measure. *How do you stop a
controller flooding the API server?* APF and client-side rate limits.

**Chapter:** [K1](../11-system-design/01-multi-tenant-kubernetes.md) (deep dive 2, noisy neighbours).

</details>

### SD-03 "Design self-service namespace onboarding for a platform with 500 developers."

`Platform · senior · developer platform`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** What a new team needs on day one: namespaces per environment, access, CI credentials, DNS, dashboards,
budgets. Who approves.

**Numbers that decide.** Requests a week, time to onboard today, the number of resources created per team.

**The crux.** Making the paved road the easiest path while keeping guardrails enforced, not optional.

**Strong outline.** A request in Git (a template with a few parameters), reviewed, then reconciled by GitOps into
namespaces, RBAC bound to identity-provider groups, quotas, network policies and observability
([E8](../05-iac-cicd-gitops/08-gitops-argocd-flux.md), [C19](../03-kubernetes/19-rbac-identity.md)). Admission policy
enforces the rules for anything created outside the template ([F8](../06-devsecops-supply-chain/08-signed-image-admission.md)).

**Failure analysis.** Drift from manual changes (reconciliation), a bad template change affecting every team (staged
rollout of templates), the GitOps controller down (no new onboarding, existing work unaffected).

**Follow-ups.** *Offboarding?* The same pipeline in reverse, with data retention rules. *Measuring success?* Time to
first deploy, tickets avoided.

**Chapter:** [K1](../11-system-design/01-multi-tenant-kubernetes.md) (the bundle, and guarding it with an admission policy).

</details>

---

## Multi-Region active-active service (K2)

### SD-04 "Design a checkout service that survives losing a whole Region."

`SRE, Cloud · staff · resilience`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** RPO and RTO the business accepts, whether orders can ever be lost or duplicated, where users are,
regulatory data location.

**Numbers that decide.** Orders a second at peak, write latency budget, cross-Region round trip (tens of milliseconds
or more, [A18](../01-foundations/18-numbers.md#numbers-to-carry-in-your-head)).

**The crux.** The data: asynchronous replication loses the lag; synchronous replication adds cross-Region latency to
every write ([D10](../04-cloud/10-resilience.md#multi-region-from-backup-to-activeactive-documentation)).

**Strong outline.** Statically stable within each Region (three zones at most 67% busy). A warm standby or
active/active chosen from the RTO. Idempotency keys so retries and failovers do not double-charge. Failover through
data-plane controls prepared in advance; standby quotas raised ahead.

**Failure analysis.** Zone (no launches needed), Region (failover runbook, started by a person, automated steps), a
partition between Regions (which side takes writes), a bad deploy (one Region at a time), replication lag spikes.

**Follow-ups.** *Active/active writes to the same order?* Partition ownership by order or user. *How do you prove the
RTO?* Regular failovers ([G15](../07-observability-sre/15-disaster-recovery.md)).

**Worked in full:** [K2](../11-system-design/02-multi-region-active-active.md), with a lab measuring conflicts and a duplicate charge across two Regions.

</details>

### SD-05 "Our service runs in one Region. The CTO wants active-active in two. Walk me through it."

`SRE, Platform · staff · resilience`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Why: availability, latency for users elsewhere, or compliance? The current RTO and RPO and incidents.

**Numbers that decide.** Cost of a second full Region, write rate, how much state is global against per user.

**The crux.** Whether active/active is needed at all. AWS calls it the most operationally complex strategy
([D10](../04-cloud/10-resilience.md#multi-region-from-backup-to-activeactive-documentation)). A warm standby may meet
the goal for less.

**Strong outline.** Make one Region statically stable first. Classify data: per-user data partitioned by home Region,
global data replicated with a chosen conflict rule, or synchronous where it must be. Route users by latency with
health checks. Deploy one Region at a time. Test evacuation regularly.

**Failure analysis.** Split brain on global data, a failover that overloads the surviving Region (each needs capacity
for both), hidden single-Region dependencies (identity, CI, DNS management).

**Follow-ups.** *How do you find hidden dependencies?* Region evacuation drills. *Cost?* Roughly double capacity
plus replication; compare with the cost of downtime.

**Chapter:** [K2](../11-system-design/02-multi-region-active-active.md) (capacity: two Regions of three zones need 3x the load, 2x a single Region's).

</details>

### SD-06 "Design a globally replicated user-profile store with low-latency reads everywhere."

`SRE · senior · data replication`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Read and write ratio, how stale a read may be, whether a user writes from several Regions at once.

**Numbers that decide.** Profiles and size (fits in memory?), reads and writes a second, Regions.

**The crux.** Consistency for the user's own writes (read-your-writes) against global latency.

**Strong outline.** A home Region per user for writes, asynchronous replicas elsewhere for reads, with read-your-writes
by routing a user's reads to the home Region for a short time after a write. Or a managed multi-Region table with
last-writer-wins if concurrent edits are rare ([D10](../04-cloud/10-resilience.md#multi-region-from-backup-to-activeactive-documentation)).
Caches with explicit invalidation.

**Failure analysis.** Home Region lost (promote a replica, accept the lag as loss), replication paused (alarms on lag),
conflict resolution silently dropping an edit.

**Follow-ups.** *Strong consistency everywhere?* Synchronous replication, paying latency on writes. *Deletion for
privacy?* Propagate deletes to replicas, caches and backups.

**Chapter:** [K2](../11-system-design/02-multi-region-active-active.md) (home Region per key; what concurrent writes did in the lab).

</details>

---

## CI/CD platform (K3)

### SD-07 "Design a CI/CD platform for 1,000 engineers."

`DevOps, Platform · staff · CI/CD`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Monorepo or many repos, languages, deploy targets, compliance needs, current pain (queue times, flaky
tests, cost).

**Numbers that decide.** Pipelines a day, minutes each, peak concurrency in working hours, cache sizes, artefact
storage growth.

**The crux.** Runner capacity and caching: queue time against cost, and isolation between untrusted builds
([E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md)).

**Strong outline.** Orchestration separated from execution ([E6](../05-iac-cicd-gitops/06-cicd-architecture.md)).
Ephemeral, autoscaled runners per job. Remote caches and a shared artefact store. Reusable pipeline templates.
Deployment through GitOps with progressive delivery ([E8](../05-iac-cicd-gitops/08-gitops-argocd-flux.md),
[E10](../05-iac-cicd-gitops/10-trunk-based-release-safety.md)). Signing and provenance on every artefact.

**Failure analysis.** CI outage blocks every team (multiple runner pools, a manual break-glass path), cache corruption,
a compromised build (short-lived credentials, isolated runners), a bad shared template.

**Follow-ups.** *How do you cut queue times without doubling cost?* Scale to the working-day curve, cache, test
selection. *Flaky tests?* Quarantine with owners and a deadline.

**Worked in full:** [K3](../11-system-design/03-cicd-platform.md), with a simulation of the runner fleet checked against Erlang C.

</details>

### SD-08 "Builds take 40 minutes and engineers wait. Redesign the pipeline."

`DevOps · senior · CI/CD`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Where the 40 minutes go: queueing, dependency download, compile, tests, image builds, approvals.

**Numbers that decide.** Each stage's time and how often its inputs change; queue time against run time.

**The crux.** Measuring before redesigning: most of the time is usually in a few stages (practice).

**Strong outline.** Trace the pipeline. Then: dependency and build caches keyed on lock files, parallel test shards,
test selection by changed paths, layer-ordered Dockerfiles, prebuilt base images, and enough runners at peak
([E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md)). Keep the slow full suite on main and the fast path on
pull requests.

**Failure analysis.** Caches serving stale or poisoned results (key on content, scope by branch), shards hiding order
dependencies, test selection missing a real dependency.

**Follow-ups.** *Target?* Agree one, such as feedback in under ten minutes. *How do you keep it fast?* Track pipeline
time as a metric with an owner.

**Chapter:** [K3](../11-system-design/03-cicd-platform.md) (split queue time from run time; warm pools).

</details>

### SD-09 "Design safe production deploys for 300 microservices."

`SRE, DevOps · senior · release engineering`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Deploy frequency, traffic, current incident causes, database changes involved.

**Numbers that decide.** Deploys a day, traffic per service (enough for a canary to show a signal?), rollback time.

**The crux.** Automatic, metric-based promotion and rollback that works for low-traffic services too.

**Strong outline.** Trunk-based development with feature flags, canaries with analysis on SLIs, progressive rollout
by zone and Region, automatic rollback ([E10](../05-iac-cicd-gitops/10-trunk-based-release-safety.md)). Expand and
contract schema migrations ([E11](../05-iac-cicd-gitops/11-database-migrations.md)). Deploy freezes driven by error
budgets ([G1](../07-observability-sre/01-slis-slos-error-budgets.md)).

**Failure analysis.** A canary too small to detect errors, a change that breaks only at full scale, a migration that
cannot be rolled back, the deploy system itself down.

**Follow-ups.** *Low traffic?* Longer bake times, synthetic traffic. *Config changes?* Same pipeline as code.

**Chapter:** [K3](../11-system-design/03-cicd-platform.md) (delivery through GitOps, trust in the pipeline).

</details>

---

## Observability platform (K4)

### SD-10 "Design a metrics and alerting platform for 2,000 services."

`SRE, Platform · staff · observability`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Users and uses (alerting, dashboards, capacity), retention, multi-tenancy, cloud or self-hosted.

**Numbers that decide.** Active series (instances x series per instance), samples a second, churn from deploys and
pods, retention. Series and churn decide memory and cost ([G3](../07-observability-sre/03-prometheus-internals.md)).

**The crux.** Cardinality control per tenant, and alerting that stays up when the platform is under stress.

**Strong outline.** Prometheus-compatible scraping near the workloads, remote write to a horizontally scaled store,
per-tenant limits on series, recording rules for SLOs and burn-rate alerts
([G2](../07-observability-sre/02-burn-rate-alerting.md)), Alertmanager routing
([G10](../07-observability-sre/10-alert-design-on-call.md)). Meta-monitoring outside the platform.

**Failure analysis.** A cardinality explosion (limits, rejection with an alert to the tenant), ingestion lag (alerts
on stale data), the store down while alerts must still fire (evaluate critical alerts close to the source).

**Follow-ups.** *Downsampling?* For long retention, not for alerting. *Who watches the watcher?* A separate,
minimal stack.

**Worked in full:** [K4](../11-system-design/04-observability-platform.md), with a lab on a cardinality explosion and a store outage.

</details>

### SD-11 "Design centralised logging that costs half what it does now."

`SRE, Platform · senior · observability`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Volume a day, retention, who queries what and how often, compliance needs.

**Numbers that decide.** GB a day by source, share that is debug or duplicate, query patterns (recent and
narrow, or old and wide).

**The crux.** Indexing cost against query needs: label-indexed stores are cheap to write but slower for wide
searches; full-text indexes are the opposite ([G8](../07-observability-sre/08-logging-loki-elk.md)).

**Strong outline.** Measure volume by source first. Drop or sample noisy logs at the agent, structured logs, short hot
retention and cheap object storage for the rest, metrics instead of logs for counts. Per-team budgets and dashboards
of their volume.

**Failure analysis.** Log pipeline backpressure (buffers on disk, not dropping silently), a burst from one service
starving others (per-source limits), losing logs needed for an incident or audit.

**Follow-ups.** *Which logs must never be sampled?* Audit and security. *How do you measure success?* Cost per GB
kept and time to answer incident queries.

**Chapter:** [K4](../11-system-design/04-observability-platform.md) (deep dive 3, and G8's measurements).

</details>

### SD-12 "Design distributed tracing for a company with 500 services."

`SRE · senior · observability`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** What questions tracing must answer (latency breakdown, errors across services), languages, budget.

**Numbers that decide.** Requests a second at the edge, spans per request, the share that can be kept.

**The crux.** Sampling: head sampling is cheap but blind to rare errors; tail sampling sees whole traces but needs all
spans of a trace at the same collector ([G7](../07-observability-sre/07-opentelemetry-tracing.md)).

**Strong outline.** OpenTelemetry SDKs with context propagation, agents, a gateway tier with trace-ID-aware load
balancing and tail sampling (keep errors and slow traces), span metrics for RED dashboards, a trace store with short
retention.

**Failure analysis.** A service that drops context (broken traces), collectors overloaded (queues, sampling
earlier), tail sampling split across gateways without trace-ID routing.

**Follow-ups.** *Linking to logs and metrics?* Trace IDs in logs, exemplars. *Cost control?* Sampling rules per
service.

**Chapter:** [K4](../11-system-design/04-observability-platform.md) (deep dive 3, and G7's measurements).

</details>

---

## Secure software supply chain (K5)

### SD-13 "Design a supply chain so that only reviewed, built-by-CI images run in production."

`Security, Platform · staff · supply chain`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Threats in scope (stolen developer credentials, compromised dependencies, build tampering), clusters,
registries, existing CI.

**Numbers that decide.** Images built a day, clusters, admission latency budget.

**The crux.** Binding what runs to how it was built: signatures and provenance produced by CI, verified at admission
([F8](../06-devsecops-supply-chain/08-signed-image-admission.md)).

**Strong outline.** Builds in isolated CI with short-lived identity; keyless signing and provenance attestations;
SBOMs and vulnerability scans as attestations; admission policy that verifies signer identity and source repository;
digests, not tags; a break-glass path that is logged.

**Failure analysis.** Admission controller down (fail closed for production, with a runbook), signing service down
(no new deploys, running workloads unaffected), a vulnerable base image (rebuild pipeline).

**Follow-ups.** *Third-party images?* Mirror, scan and sign them yourself. *Proving it works?* Try to deploy an
unsigned image in a test.

**Worked in full:** [K5](../11-system-design/05-supply-chain.md), with a lab on SBOM search and blocking at admission.

</details>

### SD-14 "A dependency in our build was compromised. Design the response and the prevention."

`Security, SRE · senior · supply chain`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Which dependency, what versions, where it ran (build only or production), what secrets it could reach.

**Numbers that decide.** Services and images that include it, time to rebuild everything.

**The crux.** Knowing quickly where it is: SBOMs per artefact, searchable.

**Strong outline.** Response: find affected artefacts from SBOMs, rotate secrets the build could read, rebuild from a
pinned good version, block the bad digests at admission, check logs for use. Prevention: pinned versions and lock
files, a proxy registry, review of new dependencies, least-privilege build credentials
([F8](../06-devsecops-supply-chain/08-signed-image-admission.md)).

**Failure analysis.** No SBOMs (manual hunting), long-lived CI secrets, rebuilds blocked by the same dependency.

**Follow-ups.** *How fast can you rebuild everything?* Measure it as a drill.

**Chapter:** [K5](../11-system-design/05-supply-chain.md) (deep dive 1: names across ecosystems, modules inside binaries).

</details>

### SD-15 "Design secrets management for 300 services across three clouds."

`Security, Platform · senior · secrets`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Kinds of secrets (database credentials, API keys, certificates), rotation needs, workload identity
available in each cloud.

**Numbers that decide.** Secret reads a second at peak, rotation frequency, number of workloads.

**The crux.** Replacing long-lived static secrets with workload identity and short-lived credentials
([D3](../04-cloud/03-iam.md), [C20](../03-kubernetes/20-pod-security-secrets.md)).

**Strong outline.** Workload identity federation per cloud, a central secrets store with dynamic credentials where
possible, secrets delivered at runtime and cached, audit logs, automated rotation.

**Failure analysis.** Secrets store down (cached credentials keep running workloads alive; plan the cache lifetime),
a leaked secret (rotation in minutes), a rotation that breaks clients (overlap periods).

**Follow-ups.** *Kubernetes Secrets?* Encrypted at rest and access-controlled, but still secrets to manage.

**Chapter:** [K5](../11-system-design/05-supply-chain.md) (deep dive 3).

</details>

---

## GPU cloud for ML teams (K6, P2 depth)

### SD-16 "Design a shared GPU cluster for 20 ML teams."

`AI-infra, Platform · staff · GPU`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Training against inference, job sizes (one GPU or many nodes), fairness rules, priorities.

**Numbers that decide.** GPUs in total, typical and largest job, utilisation today.

**The crux.** Fair sharing with borrowing and preemption, and gang scheduling for multi-node jobs
([H6](../08-ai-gpu-infra/06-scheduling-gpus.md), [H11](../08-ai-gpu-infra/11-kueue.md)).

**Strong outline.** A batch queueing layer with per-team quotas and borrowing, gang admission, priority and
preemption with checkpointing, node pools by GPU type, utilisation dashboards per team.

**Failure analysis.** A node failure killing a long job (checkpoints), fragmentation leaving GPUs idle, a team hoarding
quota.

**Follow-ups.** *Why gang scheduling?* A partly placed distributed job holds GPUs and does no work.

**Worked in full:** [K6](../11-system-design/06-gpu-cloud.md), with a scheduling simulation checked against Erlang C.

</details>

### SD-17 "Design an LLM inference platform serving several models."

`AI-infra, SRE · staff · inference`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Models and sizes, latency targets (time to first token, tokens a second), traffic shape, cost limits.

**Numbers that decide.** Requests a second, prompt and output lengths, GPU memory per model.

**The crux.** Batching and memory: throughput against latency per request
([H15](../08-ai-gpu-infra/15-inference-performance.md)).

**Strong outline.** A routing layer by model, replicas per model with autoscaling on queue depth or utilisation,
continuous batching in the serving engine, admission control and rate limits per tenant, SLOs on time to first token.

**Failure analysis.** Cold starts while loading weights (warm pools), one tenant's long prompts starving others
(limits), GPU failures.

**Follow-ups.** *Scaling signal?* Queue depth or in-flight requests rather than CPU.

**Chapter:** [K6](../11-system-design/06-gpu-cloud.md) (serving belongs in its own pool); serving in depth:
[H14](../08-ai-gpu-infra/14-model-serving-stacks.md) to [H16](../08-ai-gpu-infra/16-inference-autoscaling.md).

</details>

### SD-18 "Our GPUs are 30% utilised. Design the fix."

`AI-infra, Platform · senior · GPU`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Utilisation measured how (allocated or busy)? Idle because unallocated, or allocated and idle?

**Numbers that decide.** Allocated against busy hours by team and job type.

**The crux.** Separating scheduling waste from workload waste
([H12](../08-ai-gpu-infra/12-batch-systems-chargeback.md), [H18](../08-ai-gpu-infra/18-gpu-node-signals-dcgm.md)).

**Strong outline.** Measure both. Scheduling waste: fragmentation, quotas without borrowing, jobs waiting for whole
nodes. Workload waste: data loading stalls, small batches, notebooks holding GPUs. Fix with borrowing, idle
reclamation, sharing for small jobs, and per-team reports.

**Failure analysis.** Reclaiming a GPU in the middle of interactive work, preemption without checkpoints.

**Follow-ups.** *Chargeback?* Showback first, to build trust in the numbers.

**Chapter:** [K6](../11-system-design/06-gpu-cloud.md) (allocated is not busy; placement and sharing).

</details>

---

## Zero-downtime migration (K7)

### SD-19 "Move a 5 TB PostgreSQL database to a new major version with no downtime."

`SRE, DBRE · senior · migration`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Write rate, acceptable write pause, extensions, whether a managed service is involved.

**Numbers that decide.** Initial copy time for 5 TB, replication lag under peak writes, switchover pause.

**The crux.** Logical replication's gaps: DDL and sequences are not replicated
([D9](../04-cloud/09-rds-aurora.md#major-version-upgrades-in-place-or-bluegreen-documentation-measured-analogue)).

**Strong outline.** Build the new version alongside, replicate logically, freeze schema changes, test against the
copy, switch over by pausing writes, waiting for catch-up, advancing sequences and moving the endpoint; keep the old
side for rollback.

**Failure analysis.** Replication falls behind at peak, a DDL change breaks replication, duplicate keys after the
switch (sequences), clients caching the old endpoint.

**Follow-ups.** *Rollback after writes on the new side?* Reverse replication, or accept the window.

**Worked in full:** [K7](../11-system-design/07-zero-downtime-migration.md), with a lab on backfills, locks and replica lag.

</details>

### SD-20 "Migrate 200 services from a self-managed cluster to a managed Kubernetes service."

`Platform · staff · migration`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Why move, timeline, stateful workloads, networking and identity differences.

**Numbers that decide.** Services, their traffic and state; how many can move a week.

**The crux.** Moving traffic gradually and reversibly while both clusters run.

**Strong outline.** Make workloads cluster-agnostic first (GitOps definitions, no node assumptions), stand up the new
cluster with the same platform add-ons, move stateless services with weighted traffic shifting, then stateful ones
with data migration plans, in waves with exit criteria.

**Failure analysis.** Hidden dependencies on the old cluster (DNS names, node IPs, local storage), different defaults
in the managed service, double running cost overrun.

**Follow-ups.** *How do you pick the first service?* Low risk but representative.

**Chapter:** [K7](../11-system-design/07-zero-downtime-migration.md) (deep dive 3).

</details>

### SD-21 "Change the primary key type of a 2-billion-row table used by a live service."

`SRE, DBRE · senior · migration`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Read and write rates, foreign keys pointing to it, tolerance for dual writes.

**Numbers that decide.** Backfill rate the database can absorb without hurting production, so the backfill's duration.

**The crux.** Expand and contract with a throttled backfill ([E11](../05-iac-cicd-gitops/11-database-migrations.md)).

**Strong outline.** Add the new column, dual-write, backfill in batches with throttling on replication lag, verify,
switch reads, switch writes, drop the old column later. Each step deployable and reversible on its own.

**Failure analysis.** Locks from a naive ALTER, replication lag from the backfill, mismatched data between columns.

**Follow-ups.** *How do you verify?* Checksums or sampled comparisons.

**Chapter:** [K7](../11-system-design/07-zero-downtime-migration.md) (deep dives 1 and 2: the backfill measured).

</details>

---

## Global load balancing (K8)

### SD-22 "Design global traffic management for a service in four Regions."

`SRE, Network · staff · traffic`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Users' locations, stateful or not, failover time goal, sticky needs.

**Numbers that decide.** Traffic per Region, how fast failover must be, DNS TTLs clients honour.

**The crux.** DNS-based steering is simple but slow to move clients; anycast or a global proxy layer moves traffic
faster ([D7](../04-cloud/07-dns-edge.md), [A15](../01-foundations/15-load-balancing.md)).

**Strong outline.** Latency-based DNS with health checks for a baseline, or a global anycast edge that routes to
Regional load balancers; capacity in each Region to absorb a neighbour's share; health from real user signals.

**Failure analysis.** DNS caching longer than the TTL, a failover overloading the next Region, health checks that miss
partial failures.

**Follow-ups.** *How long does DNS failover take?* Detection plus caches (measured in D7).

**Worked in full:** [K8](../11-system-design/08-global-load-balancing.md), with a lab on long-lived connections and scale-out.

</details>

### SD-23 "Design the edge: TLS termination, WAF and routing for 100 public services."

`SRE, Network · senior · edge`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Certificates and who owns them, traffic levels, attack exposure, routing rules.

**Numbers that decide.** Requests and new connections a second at peak, certificate count.

**The crux.** Shared edge configuration owned by many teams without one team breaking another.

**Strong outline.** CDN or edge with WAF in front, regional load balancers, a gateway layer with per-team routes
(Gateway API delegation, [C14](../03-kubernetes/14-ingress-gateway.md)), automated certificates, config changes
through review and staged rollout.

**Failure analysis.** Certificate expiry, a bad WAF rule blocking real traffic (count mode first), a bad route
change for everyone.

**Follow-ups.** *TLS to the backends?* Yes, with internal PKI ([A13](../01-foundations/13-tls-pki.md)).

**Chapter:** [K8](../11-system-design/08-global-load-balancing.md) (deep dive 2).

</details>

### SD-24 "Design load balancing inside a Region for a service with long-lived connections."

`SRE · senior · load balancing`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Protocol (WebSockets, gRPC streams), connection counts and lifetimes, deploy frequency.

**Numbers that decide.** Concurrent connections, connections per backend, reconnect storm size after a deploy.

**The crux.** Balance by requests or streams rather than connections, and drain connections gently on deploy
([A15](../01-foundations/15-load-balancing.md), [D6](../04-cloud/06-load-balancers.md)).

**Strong outline.** An L7 proxy for gRPC that balances per request, connection draining with a deregistration delay
and graceful shutdown ([C10](../03-kubernetes/10-workloads.md)), reconnect with jitter, a maximum connection age so
load rebalances.

**Failure analysis.** All clients reconnecting at once, imbalance after scale-out, drains cut short.

**Follow-ups.** *L4 or L7?* L7 when one connection carries many requests.

**Chapter:** [K8](../11-system-design/08-global-load-balancing.md) (deep dive 1: measured with a scale-out).

</details>

---

## Rate limiter and API gateway (K9)

### SD-25 "Design a rate limiter for a public API with 10,000 customers."

`SRE, Platform · senior · rate limiting`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Limits per customer, per endpoint, or both; strict or approximate; where enforced.

**Numbers that decide.** Requests a second at peak, number of gateway instances, acceptable error in counting.

**The crux.** Accuracy against latency: a central counter is exact but adds a hop and a dependency; local counters are
fast but approximate.

**Strong outline.** Token bucket per key; local buckets on each gateway with periodic synchronisation, or a shared
fast store with atomic operations; return 429 with retry hints; fail open or closed chosen per endpoint
([G14](../07-observability-sre/14-reliability-patterns.md)).

**Failure analysis.** The counter store down (fail open for most, closed for abuse-prone endpoints), hot keys, clock
skew in window algorithms.

**Follow-ups.** *Fairness between customers under overload?* Per-tenant shares and load shedding.

**Worked in full:** [K9](../11-system-design/09-rate-limiter-api-gateway.md), with a lab on local, split and shared limits and a counter outage.

</details>

### SD-26 "Design an API gateway for 150 internal services."

`Platform · senior · API gateway`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Which concerns belong in the gateway (authentication, routing, rate limits, observability) and which in
services or a mesh.

**Numbers that decide.** Requests a second, latency budget the gateway may add, number of routes and owners.

**The crux.** Keeping the gateway thin and its configuration safe to change by many teams.

**Strong outline.** Stateless gateway replicas behind a load balancer, routes owned by teams through reviewed
configuration, authentication at the edge, standard telemetry, per-route timeouts and limits; business logic stays in
services.

**Failure analysis.** A config change that breaks all routes (validation, staged rollout), gateway as a single point
of failure (replicas across zones), added latency under load.

**Follow-ups.** *Gateway or service mesh?* North-south against east-west concerns.

**Chapter:** [K9](../11-system-design/09-rate-limiter-api-gateway.md) (deep dive 3).

</details>

### SD-27 "A retry storm took down our API after a brief database blip. Redesign for it."

`SRE · senior · overload`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Retry policies at each layer, timeouts, queue settings, how long recovery took.

**Numbers that decide.** Retry amplification across layers (retries multiply), capacity against offered load during
recovery.

**The crux.** Retries and queues that keep work going for callers who have already given up
([G14](../07-observability-sre/14-reliability-patterns.md)).

**Strong outline.** Retry at one layer only, with backoff, jitter and a retry budget; deadlines propagated; bounded
queues and load shedding; circuit breakers; admission control at the edge.

**Failure analysis.** The same blip with the new design: shed early, recover as soon as the database is back.

**Follow-ups.** *How do you test it?* Inject the blip under load in a drill.

**Chapter:** [K9](../11-system-design/09-rate-limiter-api-gateway.md) (fail-open latency, Retry-After) and G14 (the metastable failure, measured).

</details>

---

## Incident response and on-call (K10)

### SD-28 "Design an incident-response system for a 300-engineer organisation."

`SRE · staff · incident management`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Current pain (missed pages, chaotic incidents, slow postmortems), teams and rotations, tools.

**Numbers that decide.** Pages a week, incidents a month, on-call load per person.

**The crux.** Alerting on symptoms that matter, and a clear command structure when an incident starts
([G10](../07-observability-sre/10-alert-design-on-call.md), [G11](../07-observability-sre/11-incident-command-postmortems.md)).

**Strong outline.** SLO-based alerting with burn rates, routing by service ownership, escalation policies, incident
roles (commander, operations, communications), status pages, blameless postmortems with tracked actions.

**Failure analysis.** The paging system down (secondary channel), alert floods (grouping, inhibition), postmortem
actions never done.

**Follow-ups.** *Measuring on-call health?* Pages out of hours, actionable share, time to acknowledge.

**Worked in full:** [K10](../11-system-design/10-incident-response-system.md), with a lab on Alertmanager high availability.

</details>

### SD-29 "Design the alerting for a payments service so on-call gets paged only for real problems."

`SRE · senior · alerting`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** What "real" means to the business: failed payments, slow payments, errors with specific providers.

**Numbers that decide.** Requests a second, SLO target, the error budget a month.

**The crux.** Multi-window burn-rate alerts on user-facing SLIs, instead of causes
([G2](../07-observability-sre/02-burn-rate-alerting.md)).

**Strong outline.** SLIs for availability and latency per payment path, fast and slow burn alerts, ticket-level alerts
for slow burns, dependency dashboards for diagnosis, not paging.

**Failure analysis.** Low traffic making ratios noisy (minimum request counts), a provider failing for a minority
of payments (SLIs per provider), metrics pipeline down (alert on missing data).

**Follow-ups.** *Cause-based alerts?* Keep a few for imminent failures, like disks filling.

**Chapter:** [K10](../11-system-design/10-incident-response-system.md) (deep dive 2, and G2's measurements).

</details>

### SD-30 "Design a status and incident-communication system customers can trust."

`SRE · senior · incident communication`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Audience (customers, internal), components to report, contractual SLAs.

**Numbers that decide.** Update cadence during incidents, number of components, subscribers.

**The crux.** Independence: the status page must stay up when the product is down.

**Strong outline.** A status system hosted separately from production, components mapped to customer-facing services,
updates owned by the communications role, templates, automated suggestions from SLO alerts with human confirmation.

**Failure analysis.** The status page sharing a dependency with production (DNS, CDN, identity), stale updates, an
automatic post during a false alarm.

**Follow-ups.** *Automate fully?* Suggest automatically, publish with a person's approval.

**Chapter:** [K10](../11-system-design/10-incident-response-system.md) (deep dive 3).

</details>

### SD-31 "Design training on thousands of GPUs that survives node failures."

`AI-infra, SRE · staff · distributed training`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Job sizes, acceptable lost work, control over the training code, spare capacity, storage.

**Numbers that decide.** Failures per node and the number of nodes; time to save a checkpoint; time to notice a hang.

**The crux.** Failure is routine, so make each one cheap: notice, replace, restore, repeat as little as possible.

**Strong outline.** Gang admission; `torchrun` or equivalent with heartbeats carrying step and phase; a watchdog that names the rank and saves
evidence; spares; two-level asynchronous checkpoints written atomically; a controller that restarts from the newest valid one and stops on
repeating errors.

**Failure analysis.** Hangs nobody notices, broken checkpoints, a switch failure blamed on healthy nodes, automation that stops a healthy job.

**Follow-ups.** *Which improvement first?* Compute the share of time lost to saving, repeating, noticing and waiting, and fix the largest.

**Worked in full:** [K11](../11-system-design/11-reliable-distributed-training.md), with a simulation checked against the exact formula.

</details>

### SD-32 "Design an API platform where customers fine-tune models on our GPUs."

`AI-infra, Platform · staff · multi-tenancy`

<details markdown="1"><summary>How to run it</summary>

**Clarify.** Who owns the training loop, LoRA or full fine-tuning, which base models, data rules, what the customer gets back.

**Numbers that decide.** How busy one customer keeps a GPU, adapter and checkpoint sizes, customers per base model.

**The crux.** Sharing expensive GPUs between customers without letting them affect each other.

**Strong outline.** A control plane with idempotent submission, validation before queueing and a job state machine; GPU pools with one frozen
base model and many adapters; fair order of service per tenant; frequent small checkpoints; per-tenant storage prefixes and keys; failures
classified by cause; metering.

**Failure analysis.** A greedy tenant, a batch that crashes a shared pool, double jobs from retries, a pool failure that hits all its tenants.

**Follow-ups.** *A customer needs strict isolation?* A dedicated pool, at a higher price.

**Worked in full:** [K12](../11-system-design/12-fine-tuning-platform.md), with a simulation of sharing and fairness.

</details>
