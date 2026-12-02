# Interview bank: Platform engineering

Entries for Part J. Answer aloud before opening each block. Tags use the format `track · level · topic`.
Entries are added with each chapter; questions worked inside a chapter's interview section are not
repeated here.

---

### PLAT-01 You join as the first platform engineer. What do you build first?

`Platform · senior · platform as a product`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Product thinking before tooling.

**Strong spoken answer.** Nothing, for the first weeks: I find the users and their bottlenecks. I would
interview teams, shadow a new service from idea to production, read on-call pages and tickets, and measure
how long the common journeys take (new service, new database, first deploy). Then I pick the one journey
that costs the most teams the most time, write down the paved road that already exists, and make the
thinnest improvement that removes the bottleneck for one willing team, measured before and after. The CNCF
platforms white paper's attributes (self-service, documented, optional and composable, secure by default)
guide what "done" looks like.

**Follow-up chain.**

1. *What if leadership wants a portal next quarter?* Show the journey data; a portal over missing capabilities is a front end for nothing.

**Weak answer and red flags.** Starting with a tool choice (Backstage, an operator) before naming a user problem.

**Chapter:** [J1](../10-platform-engineering/01-platform-as-a-product.md).

</details>

### PLAT-02 Leadership asks whether the platform is worth its cost. How do you answer?

`Platform, Leadership · staff · measurement`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Outcome measures and an honest baseline.

**Strong spoken answer.** With user outcomes compared to a baseline, not the platform team's output.
Adoption and retention on the paved road; time from new service to production with monitoring, for teams
on and off the platform; lead time and change failure rate (DORA); satisfaction; and cost per service or
per deploy against the cost of each team running the same capability, including their engineering time.
I would also say what the platform does not yet do well, with the roadmap for it. Uptime of platform
components alone does not answer the question.

**Follow-up chain.**

1. *And if the numbers are bad?* Then the platform is not yet a product; the next quarter goes to the worst user journey.

**Weak answer and red flags.** "Everyone uses it" (because it is mandated).

**Chapter:** [J1](../10-platform-engineering/01-platform-as-a-product.md).

</details>

### PLAT-03 Should using the platform be mandatory?

`Platform · senior · adoption`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Separating outcomes from tools.

**Strong spoken answer.** Mandate outcomes, attract usage. Security, compliance and cost requirements
(signed images, no public buckets, budgets) are guardrails everyone must meet, enforced at admission or in
the account. Everything else should win by being better: faster, documented, and optional, so teams can
take parts of it. The CNCF maturity model describes mature adoption as drawn by the value of the offering
rather than by mandates or incentives. A mandate without a better path produces shadow infrastructure;
an attractive path with no guardrails lets risk build up off it.

**Follow-up chain.**

1. *How do you retire an old path?* Announce dates, provide migration tooling and help, and keep the date.

**Weak answer and red flags.** "Yes, otherwise people won't use it."

**Chapter:** [J1](../10-platform-engineering/01-platform-as-a-product.md).

</details>

### PLAT-04 What goes into a golden path, and how do you know it is still golden?

`Platform · senior · golden paths`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** A concrete inventory and a test for it.

**Strong spoken answer.** A template for the code skeleton, Dockerfile, Kubernetes manifests, CI workflow,
catalogue entry and docs, plus the platform behind it: the release pipeline that pins and signs images,
default dashboards, alerts and an SLO starter, and support. I test the template like code: generate a
service, run every guardrail on it, build and run it. In a handbook lab the generated service passed all of
Checkov's Kubernetes, Dockerfile and Actions checks, F8's Kyverno policies and the Backstage catalogue rules,
and built and ran read-only; a copy edited the way services drift failed five of seven guardrails. That test
runs on every template change.

**Follow-up chain.**

1. *What did the guardrails miss?* An action pinned by tag instead of SHA; the template's default is what prevented it.

**Weak answer and red flags.** "A cookiecutter repo" with nothing about the platform or testing.

**Chapter:** [J2](../10-platform-engineering/02-idp-backstage-golden-paths.md).

</details>

### PLAT-05 We want to adopt Backstage. What do you ask first?

`Platform · senior · developer portals`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing what Backstage is and is not.

**Strong spoken answer.** What problem it solves for us. Backstage is a framework for a portal around a
software catalogue, templates, TechDocs and plugins; it is not the platform. It pays off when there are
enough services that finding owners, docs and dependencies is a real cost, and when someone will own the
portal as a product and keep the catalogue fed from `catalog-info.yaml` files in each repository. If the
bottleneck is missing self-service capabilities, a portal over them is a front end for nothing; I would
build the golden path first and add the portal when discovery is the problem.

**Follow-up chain.**

1. *How do you keep the catalogue accurate?* Entries live next to the code and are discovered automatically; ownership checks in CI.

**Weak answer and red flags.** "Backstage will give us a platform."

**Chapter:** [J2](../10-platform-engineering/02-idp-backstage-golden-paths.md).

</details>

### PLAT-06 We renamed a field in our platform CRD and served both versions. What can go wrong?

`Platform · senior · API versioning`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** CRD conversion and stored versions.

**Strong spoken answer.** With conversion strategy `None` the API server only changes `apiVersion`, assuming
the schemas are the same. In a handbook lab, a Database created through the old version with `sizeGB: 200`
was stored as the new version with the old field pruned, so it read back with the 20 GB default: a silent
value change. Because the new version also added a required field, the old object could not even be
relabelled until fixed. For a rename I would add a conversion webhook or migrate objects, keep both fields
for a while, prefer optional fields with defaults, emit deprecation warnings, and drop a version only after
`status.storedVersions` no longer lists it.

**Follow-up chain.**

1. *How do clients learn about the deprecation?* `deprecationWarning` is returned to kubectl on every use; publish dates too.

**Weak answer and red flags.** "Kubernetes converts between versions automatically."

**Chapter:** [J3](../10-platform-engineering/03-self-service-platform-apis.md).

</details>

### PLAT-07 How do you stop developers from going around your platform API?

`Platform, Security · senior · abstraction and RBAC`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** RBAC as part of API design.

**Strong spoken answer.** Grant the abstraction, not the mechanism. In a lab, a Role let a developer create
`databases.platform.example.com` while `kubectl auth can-i` answered no for StatefulSets and Secrets; the
controller holds the broader permissions. Then make the abstraction good enough that going around it is not
attractive: the knobs teams need, defaults that are right, status they can read, and a documented escape
hatch for the rare team that must own the details. If many teams ask for exceptions, the API is missing a
knob.

**Follow-up chain.**

1. *What validates their input?* The CRD schema and CEL rules in the API server, before any controller runs.

**Weak answer and red flags.** "We tell them not to."

**Chapter:** [J3](../10-platform-engineering/03-self-service-platform-apis.md).

</details>

### PLAT-08 Two teams share nodes and one complains about latency. Requests are set. What could still be wrong?

`Platform, SRE · senior · noisy neighbours`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** How CPU requests actually protect a workload.

**Strong spoken answer.** A CPU request is a scheduler reservation and, under contention, a kernel weight.
In a handbook lab a BestEffort neighbour spinning eight CPUs tripled a probe's latency; requesting one CPU
brought it back to normal when the node's four CPUs were dedicated cores, but did nothing when the node sat
under a parent CPU quota, where the whole node was throttled at once. So I check whether there is a nested
quota (a capped VM or a parent cgroup), whether the neighbour is BestEffort or unlimited, throttling metrics,
and API server latency. Limits on the noisy tenant helped in both cases; a dedicated node pool removes the
question.

**Follow-up chain.**

1. *What about disk and network?* Not covered by quotas; node isolation is the documented answer.

**Weak answer and red flags.** "Requests guarantee CPU."

**Chapter:** [J4](../10-platform-engineering/04-multi-tenant-cluster-design.md).

</details>

### PLAT-09 Namespace per team, virtual cluster per team or cluster per team?

`Platform · staff · tenancy`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** A decision with flipping factors.

**Strong spoken answer.** Namespaces on shared clusters for trusted internal teams with standard needs:
cheapest, with RBAC, quota, LimitRange, Pod Security, NetworkPolicy and a guard so tenants cannot undo the
bundle. Dedicated node pools when a tenant is heavy or sensitive. A virtual control plane when a team needs
cluster-level objects such as CRDs or webhooks. A cluster per tenant for untrusted tenants, regulatory
boundaries, or when one tenant's incident must not touch others. The Kubernetes multi-tenancy docs note that
without a virtual control plane the API server is still shared, so control-plane fairness (API Priority and
Fairness, object quotas) is part of the plan either way.

**Follow-up chain.**

1. *How do you keep many clusters cheap?* The same templates and GitOps for every cluster; fleet upgrades in waves.

**Weak answer and red flags.** "Always one cluster per team for isolation" with no cost reasoning.

**Chapter:** [J4](../10-platform-engineering/04-multi-tenant-cluster-design.md), [K1](../11-system-design/01-multi-tenant-kubernetes.md).

</details>

### PLAT-10 How do you introduce a new mandatory policy across 300 services without an outage?

`Platform, Security · senior · guardrails rollout`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Rollout discipline backed by evidence.

**Strong spoken answer.** First make the paved road comply, so new services pass by default. Then run the
policy in audit and read the reports: every violator gets an owner. Warn, so developers see the message on
every apply. Burn down violations, with time-boxed exceptions where needed. Only then enforce, new namespaces
first. A handbook lab showed why the order matters: after a switch straight to deny, an existing violating
Deployment could not be updated or scaled, and a deleted pod was never replaced. The rule also runs in the
pull request, so teams learn in seconds instead of at deploy time.

**Follow-up chain.**

1. *What if a team cannot comply in time?* An exception with a reason, an owner and an expiry, reviewed by the policy owner.

**Weak answer and red flags.** "Turn it on and fix what breaks."

**Chapter:** [J5](../10-platform-engineering/05-policy-and-guardrails.md), [F3](../06-devsecops-supply-chain/03-kyverno-admission.md).

</details>

### PLAT-11 Your platform team is asked to prove it improved delivery. What do you measure, and what do you refuse to measure?

`Platform, Leadership · senior · metrics`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** DORA and SPACE used honestly.

**Strong spoken answer.** Per key service, DORA's five metrics as trends: change lead time, deployment
frequency, failed deployment recovery time, change fail rate and deployment rework rate, with written
definitions. Plus time to first production deploy for new services, developer satisfaction and friction from a
survey (SPACE asks for several dimensions together), platform adoption, and SLO attainment. I refuse rankings,
individual activity counts and single-metric targets. On a synthetic log in the handbook, splitting healthy
deploys three ways doubled frequency and halved the fail rate without shipping anything new, and relabelling
rollbacks zeroed the fail rate while the rework rate still showed the incidents: that is why the set matters.

**Follow-up chain.**

1. *Where does the data come from?* Deployment events emitted by the platform's pipeline, so every team gets the same definitions.

**Weak answer and red flags.** "Commits per engineer" or "deploys per day for every team".

**Chapter:** [J6](../10-platform-engineering/06-devex-metrics-dora-space.md).

</details>

### PLAT-12 How should we split the cost of a shared Kubernetes cluster between teams?

`Platform, FinOps · senior · cost allocation`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing what each allocation model rewards.

**Strong spoken answer.** By the larger of what each team requested and what it used, the OpenCost rule.
In a handbook lab with an assumed price, allocating by requests let a BestEffort team using two cores pay
nothing; allocating by usage let a team reserving two idle cores pay nothing; by max(request, usage) both paid
and idle fell from 37 or 58 percent of the node to 4. Idle and platform overhead are separate, visible lines
owned by the platform, and the rules are published. I start with showback and unit costs per service, and
reconcile the allocation with the invoice every month.

**Follow-up chain.**

1. *What input mistakes have you seen?* The lab node reported 32 allocatable CPUs while pinned to 4; priced from that, it looked 5.6 times as expensive.

**Weak answer and red flags.** "Split it evenly" or "by usage, it's fairest".

**Chapter:** [J7](../10-platform-engineering/07-cost-showback-chargeback.md).

</details>

### PLAT-13 Should we build our own internal developer portal or buy one?

`Platform, Leadership · senior · build vs buy`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** A framework, not a preference.

**Strong spoken answer.** First, is it differentiating? A portal usually is not, so the default is not to build.
Then a three-year TCO for build, buy and self-hosting open source, counting people for integration, operation,
upgrades and support, not only licences, and the cost of leaving. In a worked model in the handbook with invented
numbers for 400 engineers, buying won, but self-hosting won at 550 engineers, at a higher seat price, or once the
exit was counted, and building won nowhere. So I would verify the inputs that decide it (seat growth, renewal
pricing, real operating effort), negotiate exit terms, keep a thin abstraction in front of it, and record the
decision with a date to revisit.

**Follow-up chain.**

1. *When would you build?* If it were our differentiation, if nothing met a hard constraint, or if scale made buying cost more than a team.

**Weak answer and red flags.** "Open source is free" or "we can build it in a quarter".

**Chapter:** [J8](../10-platform-engineering/08-build-vs-buy.md).

</details>

### PLAT-14 Three internal teams want their own clusters "for isolation". What do you offer?

`Platform · senior · tenancy models`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Matching isolation to the need instead of defaulting to clusters.

**Strong spoken answer.** I ask what they need isolated. Most internal needs are control plane needs: CRDs, operators,
webhooks, cluster-admin, a different Kubernetes version; a virtual cluster gives those in about a minute, and its
control plane cost a few hundred MiB in a lab. Noisy-neighbour concerns are solved with requests, limits, API
fairness and maybe a dedicated node pool. Real data plane isolation (untrusted code, regulated data) needs
dedicated nodes, sandboxing or separate clusters. I would price each option, including the platform team's time
per extra cluster, and offer the cheapest model that meets the stated need.

**Follow-up chain.**

1. *What would make you give them clusters?* A compliance boundary, external customers, or needs that conflict with the shared cluster's configuration (kernel, CNI, admission).

**Weak answer and red flags.** Saying yes to a cluster per team without a fleet plan.

**Chapter:** [C24](../03-kubernetes/24-multi-tenancy-cost.md), [J4](../10-platform-engineering/04-multi-tenant-cluster-design.md).

</details>
