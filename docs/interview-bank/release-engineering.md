# Release engineering

Questions on trunk-based development, merge queues, feature flags, rollouts and rollback, release
trains and freezes, delivery metrics, progressive delivery and database changes in releases. Each entry
has a spoken answer, a follow-up chain and the weak answer to avoid. Entries are added with chapters E9 to
E11.

---

### RE-01 Two pull requests each passed CI, merged without conflicts, and main is now broken. How, and how do you stop it?

`DevOps, Platform · senior · integration`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Semantic merge skew and what a merge queue does.

**Strong spoken answer.** Each pull request was checked against a merge with main as it was when its CI
ran, not the main it finally landed on, and Git only detects textual conflicts. In a lab, one branch renamed `price()` and updated its
callers, another added a new caller of `price()`; both were green, both merged cleanly, and main failed
with `AttributeError`. The fix is to test the merged result before it lands: a merge queue (GitHub) or
merge train (GitLab) builds a temporary branch of the latest base plus the changes ahead in the queue,
runs the required checks there (`merge_group` event), and drops a change that fails; a simulated step
of that in the lab rejected the second branch. Workflows must trigger on `merge_group`, or required checks
never report. Short-lived branches make it rarer; "require branches to
be up to date" works for low traffic but serialises everyone.

**Follow-up chain.**

1. *Cost?* Queue latency and CI minutes; batching and build concurrency trade them off.
2. *What if main breaks anyway?* Revert first, fix second; the person who broke it is not the bottleneck.

**Weak answer and red flags.** "Tell people to rebase more." "If CI was green it is fine."

**Chapter:** [E10](../05-iac-cicd-gitops/10-trunk-based-release-safety.md#a-merge-that-breaks-main-although-both-branches-were-green-measured-git).

</details>

### RE-02 How do feature flags work, and what goes wrong with them?

`DevOps, Platform · senior · release`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Deploy versus release, flag delivery and flag debt.

**Strong spoken answer.** A flag decides at run time whether code runs, so code can be deployed dark and
released separately, to a percentage or a cohort, and turned off without a deploy. Delivery matters: in a
lab, a flag in a mounted ConfigMap file reached three pods at different times over more than a minute
(+1.4 s, +60.3 s, +73.1 s in run 8; +0.7 s, +76.2 s, +82.2 s in run 9), so replicas disagreed, and the same value as an environment variable did not change until the
pods were restarted. Flag systems put an SDK behind a vendor-neutral API such as OpenFeature, with a
provider that streams or polls configuration (or evaluates remotely), so changes reach every replica
quickly and can target users. What goes wrong: stale flags
nobody removes, untested combinations, flags used as configuration forever, and a flag service outage
(so SDKs need defaults and caching).

**Follow-up chain.**

1. *Kinds of flags?* Release, experiment, ops (kill switch) and permission toggles, with different lifetimes.
2. *How do you test with flags?* Both states of each flag in CI for the code that uses it, and limits on
   how many flags overlap.

**Weak answer and red flags.** "We use environment variables for flags." "Flags are free."

**Chapter:** [E10](../05-iac-cicd-gitops/10-trunk-based-release-safety.md#feature-flags-deploy-is-not-release-measured-kind).

</details>

### RE-03 What does Kubernetes do when a new version is bad, and what should you add?

`DevOps, SRE · senior · rollouts`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** What a Deployment rollout protects against and what it does not.

**Strong spoken answer.** Two different bad versions. One that never becomes ready: readiness keeps
it out of the Service's endpoints, so users see nothing (zero errors in a lab with `maxUnavailable` 0
and with 1; the setting only changed how many old pods carried the traffic), and after
`progressDeadlineSeconds` (600 by default; 30 in the lab) the Deployment reports `Progressing=False` with
`ProgressDeadlineExceeded` and `kubectl rollout status` exits 1, and that is all: no automatic rollback,
the spec still names the bad version. One that passes its probe but is wrong: in the lab, with the probe
on a static file, the rollout completed in under two seconds and every request failed until the undo
(34 to 37 errors); with the probe on the app endpoint the same version stalled with zero errors. So gate
the pipeline on rollout status, probe the serving path, and add progressive delivery with metric analysis
and automatic abort (Argo Rollouts, E9) for what probes cannot see.
`rollout undo` is fast because it is just a rollout to the previous ReplicaSet, but needs revision
history (with `revisionHistoryLimit: 0` the lab got "no rollout history found").

**Follow-up chain.**

1. *Under GitOps?* Revert the commit, or the controller re-applies the bad version.
2. *`minReadySeconds`?* It delays "available", which slows a rollout, but does not judge correctness.

**Weak answer and red flags.** "Kubernetes rolls back automatically." "Readiness probes catch bad releases."

**Chapter:** [E10](../05-iac-cicd-gitops/10-trunk-based-release-safety.md#rollouts-that-go-wrong-rollback-and-roll-forward-measured-kind).

</details>

### RE-04 What are the DORA metrics, and how do teams game them?

`Platform, Engineering management · staff · metrics`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Precise definitions and metric hygiene.

**Strong spoken answer.** DORA now lists five: throughput is change lead time (commit to production),
deployment frequency and failed deployment recovery time (renamed from time to restore in 2023);
instability is change fail rate (deployments needing immediate intervention) and deployment rework rate
(unplanned deployments caused by incidents, added in 2024). They are meant per application or service,
as trends. Gaming is easy: on a synthetic Git history in a lab, counting each deploy three times took
2.5 deploys a day to 6.8 and change fail rate from 14% to 5%, measuring from merge instead of first commit
cut lead time from 4 h to 1 h, and relabelling one failure halved recovery time, while rework rate still
counted that failure's unplanned fix. DORA's guide warns
against using them as goals, comparing disparate teams or competing. So compute them from systems with
fixed definitions, show trends, pair them with SLOs, and never rank people with them.

**Follow-up chain.**

1. *What counts as a failure?* Rollback, hotfix or incident flag-off, decided in incident review.
2. *Elite versus low performers?* Benchmarks from the survey describe clusters, not targets for a team.

**Weak answer and red flags.** "Deployment frequency per engineer." "We hit elite last quarter."

**Chapter:** [E10](../05-iac-cicd-gitops/10-trunk-based-release-safety.md#dora-metrics-and-how-they-are-gamed-definitions-from-documentation-computed-on-a-synthetic-history).

</details>

### RE-05 How do you rename a column without downtime?

`DevOps, Backend, Platform · fundamental · migrations`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Expand and contract, and compatibility between app versions during a deploy.

**Strong spoken answer.** A direct `RENAME COLUMN` is instant and breaks every running instance of the old
code at once; in a lab the running v1 failed every statement touching the column. Instead: expand (add
the new column, keep both in sync for inserts and updates with a trigger or dual writes, backfill in
key-range batches, every DDL statement with `lock_timeout`), migrate (deploy code that reads the new
column and writes both, then code that uses only the new one), contract (drop the sync and the old column
once no running or rollback-able version needs it). In the lab, v1 kept running through the expand step
without an error, then v1 and v2 ran together with zero errors and saw each other's inserts and updates;
after contract, v1 failed every statement, which is why contract comes a release or more later.

**Follow-up chain.**

1. *Why batches?* One huge UPDATE is one long transaction: locks, table bloat, replication lag. Even
   batched, the lab's 2 M-row backfill wrote about 900 MB of WAL and left about 2 M dead tuples.
2. *Trigger or dual write?* Triggers need no app change but hide logic and must cover updates; dual
   writes are explicit and testable but both versions must handle them.

**Weak answer and red flags.** "Rename it in a maintenance window." "Deploy the code and the rename together."

**Chapter:** [E11](../05-iac-cicd-gitops/11-database-migrations.md#renaming-a-column-with-zero-downtime-expand-and-contract-measured).

</details>

### RE-06 Where do database migrations run in your pipeline, and how do you keep them safe?

`DevOps, Platform · senior · pipelines`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Ordering, ownership and guards.

**Strong spoken answer.** As an explicit, ordered step before the rollout, as a pipeline job or a GitOps
PreSync hook, with a migration tool that keeps a history table (Flyway, Liquibase, Atlas). The migration
must be an expand step that the currently running version tolerates, because it keeps serving during the
rollout and after a rollback; contract migrations are a later step, gated on the oldest deployable
version. Never from every replica at start-up. Every migration session sets `lock_timeout` and retries: in
a lab, an instant `ADD COLUMN` that waited behind a 12-second transaction made all later reads queue
behind it; `lock_timeout = '2s'` capped that stall at about two seconds, and each retry would stall
traffic again for up to that long. Indexes are built `CONCURRENTLY` in a
non-transactional migration, constraints added `NOT VALID` and validated later, and migrations are linted
in CI and tested on production-sized data.

**Follow-up chain.**

1. *The PreSync migration failed. Now what?* The new version never rolled out; fix forward; migrations
   must be safe to rerun.
2. *How do you know a migration rewrites the table?* Check the docs for the form, or watch
   `pg_relation_filenode` change on a copy.

**Weak answer and red flags.** "Each pod runs migrations on start-up." "Migrations are fast, so we do not
need timeouts."

**Chapter:** [E11](../05-iac-cicd-gitops/11-database-migrations.md#transactional-ddl-and-ordering-migrations-in-a-pipeline-measured-then-documentation).

</details>

### RE-07 Plan a zero-downtime migration of 200 services to a new Kubernetes cluster.

`Platform, SRE · staff · migration`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Migration as a sequence of reversible steps.

**Strong spoken answer.** Expand, migrate, contract. First make workloads portable: GitOps definitions, no node names,
node IPs or local volumes, and an inventory of dependencies. Stand up the new cluster with the same add-ons and
policies. Move in waves, low risk but representative first, stateless before stateful. For each service, shift traffic
by weight at the edge or gateway while comparing SLIs; rolling back is moving the weight back. Stateful services move
with a data plan: replication, a short cutover and a way back. Each wave has exit criteria. The receiving cluster must
carry a service's full load before its weight reaches 100%. Finish by decommissioning the old cluster on a date.

**Follow-up chain.**

1. *Hidden dependencies?* Allowlists with node IPs, hard-coded names, local disks: a pilot wave finds them.
2. *Cost?* Both clusters run during the move; set the end date up front.

**Weak answer and red flags.** "A weekend big-bang cutover." No rollback path.

**Chapter:** [K7](../11-system-design/07-zero-downtime-migration.md#deep-dive-3-moving-200-services-to-a-new-cluster-sd-20-method).

</details>

### RE-08 Your canary was aborted, yet customers still complained. Why, and what do you change?

`SRE · senior · canary exposure`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Exposure is weight x error rate x time.

**Strong spoken answer.** A canary limits who sees a bad version; it does not prevent it. In a handbook lab one pod in
five served a version with a 30% error rate for the 20 seconds its analysis took, and 2.5 to 3.9% of users' requests
failed before the abort. Levers: a smaller first step (a traffic router gives exact small weights; replica counting
cannot go below one pod), a faster or more sensitive analysis, synthetic checks before real traffic, and blue/green
or flags for changes where any exposure is unacceptable.

**Follow-up chain.**

1. *Why not make the analysis instant?* Too few samples cannot tell a bad version from noise; there is a floor.

**Weak answer and red flags.** "The canary failed, so nobody was affected."

**Chapter:** [E9](../05-iac-cicd-gitops/09-progressive-delivery.md).

</details>

### RE-09 Your canary analysis fails good releases about once a week. Diagnose.

`SRE · senior · analysis noise`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Measurement quality.

**Strong spoken answer.** Check what the analysis measures and when. Common causes: measuring a target in
transition (in a lab, a pre-promotion run that started while the preview Service's endpoints were changing counted
connection errors and failed a good version at 3%; an initial delay fixed it), too few samples for the threshold,
absolute thresholds that background errors cross, and metrics that include the stable version. Fixes: wait for
readiness, more samples, compare canary with stable rather than with a fixed number, and an inconclusive state
instead of failure when data is thin.

**Follow-up chain.**

1. *What did the fix cost?* The delay lengthened exposure to genuinely bad canaries (7 errors became 20 to 31 in the lab).

**Weak answer and red flags.** Raising the threshold until it never fails.

**Chapter:** [E9](../05-iac-cicd-gitops/09-progressive-delivery.md).

</details>

### RE-10 Canary, blue/green or feature flags?

`Platform · fundamental · release strategies`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Exposure, capacity and reversibility.

**Strong spoken answer.** Canary sends a growing share of real traffic to the new version with analysis between
steps: limited exposure, no double capacity, needs good metrics. Blue/green runs a full new copy behind a preview
Service and switches all traffic after analysis: in the lab users saw zero errors from a bad version, but it costs
double capacity and the switch is all-at-once. Flags release behaviour without deploying, per user or tenant, and
turn off instantly, at the cost of flag debt. They combine: deploy with a canary, release risky features behind flags.

**Follow-up chain.**

1. *Which for a payment flow?* Flags for the behaviour, canary or blue/green for the binary, with a tight SLI gate.

**Weak answer and red flags.** Treating them as interchangeable names.

**Chapter:** [E9](../05-iac-cicd-gitops/09-progressive-delivery.md), [E10](../05-iac-cicd-gitops/10-trunk-based-release-safety.md).

</details>
