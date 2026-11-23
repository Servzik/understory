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

**Strong spoken answer.** Each pull request was tested against the main it last saw, not the main it
landed on, and Git only detects textual conflicts. In a lab, one branch renamed `price()` and updated its
callers, another added a new caller of `price()`; both were green, both merged cleanly, and main failed
with `AttributeError`. The fix is to test the merged result before it lands: a merge queue (GitHub) or
merge train (GitLab) builds a temporary branch of the latest base plus the changes ahead in the queue,
runs the required checks there (`merge_group` event), and drops a change that fails; in the lab that
rejected the second branch and kept main green. Short-lived branches make it rarer; "require branches to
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
lab, a flag in a mounted ConfigMap file reached three pods at +0.6, +60 and +74 seconds, so replicas
disagreed for about a minute, and the same value as an environment variable did not change until the pods
were restarted. Flag services with in-process SDKs (OpenFeature as the vendor-neutral API) evaluate
locally from streamed configuration, so changes are fast and targeted. What goes wrong: stale flags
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

**Strong spoken answer.** Two different bad versions. One that never becomes ready: with
`maxUnavailable: 0` the old pods keep serving, so users see nothing (zero errors in about 200 requests in
a lab), and after `progressDeadlineSeconds` (600 by default; 30 in the lab) the Deployment reports
`Progressing=False` with `ProgressDeadlineExceeded`, and that is all: no automatic rollback, the spec
still names the bad version. One that becomes ready but is wrong: the rollout completes (under two
seconds in the lab) and every request it serves fails until someone rolls back; the lab saw about 35
errors over eight seconds. So add an alert on the progress condition, readiness that checks real
serving, and progressive delivery with metric analysis and automatic abort (Argo Rollouts, E9).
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
as trends. Gaming is easy: in a lab, the same Git history went from 2.1 to 6.4 deploys a day and from 17%
to 6% change fail rate by splitting each deploy into three, from 4 h to 1 h lead time by measuring from
merge instead of first commit, and from 2 h to 1 h recovery by relabelling one failure. DORA's guide warns
against using them as goals, comparing disparate teams or competing. So compute them from systems with
fixed definitions, show trends, pair them with SLOs, and never rank people with them.

**Follow-up chain.**

1. *What counts as a failure?* Rollback, hotfix or incident flag-off, decided in incident review.
2. *Elite versus low performers?* Benchmarks from the survey describe clusters, not targets for a team.

**Weak answer and red flags.** "Deployment frequency per engineer." "We hit elite last quarter."

**Chapter:** [E10](../05-iac-cicd-gitops/10-trunk-based-release-safety.md#dora-metrics-and-how-they-are-gamed-computed-in-the-lab-definitions-from-documentation).

</details>
