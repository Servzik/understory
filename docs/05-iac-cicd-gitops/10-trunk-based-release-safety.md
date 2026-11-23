# E10 Trunk-based development and release safety

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-11-24
**Prerequisites:** [E6](06-cicd-architecture.md) (pipelines, build once), [E8](08-gitops-argocd-flux.md)
(GitOps, sync windows), [C10](../03-kubernetes/index.md) (Deployments and rollouts). Canary analysis and
blue/green with Argo Rollouts are E9; schema changes during a release are E11.

**Progress**

- [ ] I can explain why trunk-based development with short-lived branches reduces risk, and what a merge queue adds
- [ ] I can separate deploy from release with feature flags, and say how a flag change reaches running code
- [ ] I can predict what a Kubernetes rollout does with a version that never becomes ready, and with one that is ready but wrong
- [ ] I can choose between rollback and roll-forward, and say what neither can undo
- [ ] I can define the DORA metrics and show how each is gamed
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Most outages are caused by changes, and most change pain comes from batching: long-lived branches that
merge in big pieces, release days that ship a month of work at once, freezes that pile changes up behind
them. Trunk-based development, feature flags and automated, reversible rollouts all aim at the same
thing: many small changes, each easy to test, easy to see and easy to undo, so that a deploy is boring.
Interviewers ask "why trunk-based?", "how do you make a deploy boring?" and "what are the DORA metrics,
and how do they get gamed?". The lab measures the mechanisms behind the answers: a merge that breaks main
although both branches were green, how a flag change reaches running pods, what Kubernetes does (and does
not do) with a bad version, and how the delivery metrics move when you change the definitions.

## Mental model

```text
 integrate      trunk (main) is always releasable; branches live hours, not weeks; every merge is tested
                as the merged result (merge queue), not as the branch alone
 deploy         put a new version into production (an artefact, by digest, E6): frequent, automated, reversible
 release        expose behaviour to users: a flag flip, a percentage, a cohort; independent of deploy
 detect         readiness gates pods; health and error metrics gate the rollout (canary, E9)
 recover        roll back (previous version) or roll forward (a fix); neither undoes data changes (E11)
 measure        DORA: change lead time, deployment frequency, failed deployment recovery time (throughput);
                change fail rate, deployment rework rate (instability), per service, not per person
```

## How it actually works

### The lab

The lab script ([lab page](../labs/gitops.md), `run-e10.sh` in `labs/13-gitops-argocd`) uses plain Git with
a two-file Python project and a one-line "CI" (run every `test_*.py`), and a one-node kind cluster
(Kubernetes 1.37) running a busybox `httpd` with a CGI script as the application: `MODE=ok` answers
`version=vN file-flag=... env-flag=...`, `MODE=fail` answers HTTP 500, and `MODE=unready` never creates the
file its readiness probe checks. A client pod calls the Service every 0.2 s and logs a timestamp (to the
second) with each answer. Figures are from runs 4 and 5 of the script, which passed 4 of 4 checks each
(runs 1 to 3 found bugs in the script itself; the lab page lists them).

### A merge that breaks main although both branches were green (measured, Git)

Branch A renamed `price()` to `gross_price()` and updated every caller on main. Branch B, cut from the
same main, added `invoice.py`, a new caller of `price()`.

| Step | Result |
|---|---|
| CI on branch A, CI on branch B | both exit 0 |
| Merge A, then merge B, into main | both `git merge` exit 0, no conflicted files |
| CI on main | exit 1: `AttributeError: module 'pricing' has no attribute 'price'` |
| Merge queue instead: test main-with-A plus B before B lands | exit 1, so B is rejected; main stays green (exit 0) |

Git merges text, not meaning: two changes that touch different files never conflict, however much they
depend on each other. A pull request's checks prove the branch works against the main it last saw, not
against the main it will land on. GitHub's merge queue (and GitLab's merge trains) close that gap: each
queued pull request is tested on a temporary branch made of the latest base plus the pull requests ahead
of it, through the `merge_group` event; a failure removes that pull request and rebuilds the group
without it. The cost is queue latency and CI capacity (batched groups, a build concurrency setting from
1 to 100 in GitHub's case). The longer branches live, the more skew piles up, which is the practical
argument for trunk-based development: DORA's capability page describes merging into trunk at least
daily, branches that last no more than a few hours, three or fewer active branches, and no code freezes.

### Feature flags: deploy is not release (measured, kind)

The same ConfigMap fed the app twice: as a mounted file (`/flags/checkout`) and as an environment variable
(`CHECKOUT_ENV`, by `configMapKeyRef`). The lab changed both keys to `on`.

| After the ConfigMap change | Result (runs 4 and 5) |
|---|---|
| Each of the three pods reading the mounted file | saw `on` at different times: +0.6 s, +62.8 s and +76.7 s in run 4; +0.6 s, +60.3 s and +73.9 s in run 5 |
| All three updated | within 74.7 to 77.5 s |
| Six answers through the Service, then 30 s later | `file-flag=on env-flag=off`: the env var did not change |
| `kubectl rollout restart` (1.6 to 1.8 s) | `file-flag=on env-flag=on` |

That is the Kubernetes mechanism behind flags held in ConfigMaps: a mounted file is refreshed by each
pod's kubelet on its own schedule (the ConfigMap page describes the delay as the kubelet sync period plus
cache propagation), so for about a minute different replicas disagree, and an environment variable is
read once at container start, so changing it is a deploy. Real flag systems avoid both problems with an
SDK that evaluates flags in process from a streamed or polled configuration (OpenFeature is the
vendor-neutral API for that), which also gives per-user targeting and percentages. Pete Hodgson's
taxonomy is the useful interview vocabulary: release toggles (hide unfinished work; days to weeks),
experiment toggles (A/B cohorts), ops toggles (kill switches, load shedding) and permission toggles
(entitlements, long-lived). Flags are debt: each needs an owner and an expiry, or the code fills with dead
branches and untested combinations.

### Rollouts that go wrong, rollback and roll-forward (measured, kind)

`shop` had 3 replicas, `maxSurge: 1`, `maxUnavailable: 0`, and a readiness probe every second.

| Case | Result (runs 4 and 5) |
|---|---|
| Defaults on a Deployment that sets neither | `progressDeadlineSeconds` 600, `revisionHistoryLimit` 10 |
| a) v2 never becomes ready (deadline set to 30 s) | `Progressing=False`, `ProgressDeadlineExceeded` after 29.9 to 30.2 s; 10 s later the spec still said v2 (no automatic rollback); pods: one `0/1`, three `1/1` |
| Traffic during the stalled rollout and its `kubectl rollout undo` | 199 to 205 requests, **0 errors**, all answered by v1; the undo completed in 0.2 to 0.3 s |
| b) v3 ready but every request fails | rollout complete in 1.7 s; undo started 5 s later and completed in 1.7 to 1.8 s |
| Traffic during the bad rollout and its undo | 58 to 63 requests, **33 to 35 errors**, from +1 to +2 s until +8 to +10 s after the apply (1 s resolution) |
| c) Roll forward to a fixed v4 | complete in 1.6 to 1.7 s; revisions kept `1 3 5 6 7` |
| d) `revisionHistoryLimit: 0`, then `kubectl rollout undo` | one ReplicaSet left; `error: no rollout history found for deployment "nohist"` |

Three lessons. Readiness plus `maxUnavailable: 0` is a real safety net for a version that cannot start:
the old pods kept serving and users saw nothing, but Kubernetes only reported the stall, it did not roll
back, so something (a person, a pipeline watching the `Progressing` condition, Argo Rollouts) has to act;
with the default 600 s deadline it would not even report for ten minutes. Readiness does not catch a
version that starts but is wrong: v3 passed its probe, the rollout completed in under two seconds, and
every request it served failed until the undo, so the error window was exactly as long as it took to
notice and react. That is what canaries with metric analysis (E9) are for. And `rollout undo` is a new
rollout to the previous ReplicaSet's template, so it is as fast as any rollout and needs the old
ReplicaSet to exist; with no history there is nothing to undo, and a GitOps controller would re-apply the
bad version from Git anyway, so under GitOps the rollback is a revert commit (E8).

**Rollback or roll-forward?** Roll back when the previous version is known good and nothing incompatible
has happened since (schema, message formats, external contracts); it is the fastest way to stop the
bleeding. Roll forward when the fix is small and the pipeline is fast, or when rolling back is unsafe
because data or contracts have moved on: after an expand-and-contract migration's contract step, the old
version may not work at all (E11). Either way, neither undoes data written by the bad version. The
deciding question in an incident is "what restores service fastest with the least new risk?".

### Release trains, freezes and making deploys boring (documentation)

- **Release trains** ship whatever is ready on a fixed schedule (mobile apps, regulated products); they
  limit the blast radius of coordination but batch changes. With trunk-based development, the train is
  cut from trunk, and unfinished work rides dark behind flags.
- **Change freezes** stop changes before a peak; DORA's trunk-based guidance argues against code freezes
  during normal work. The honest trade-off: a freeze lowers change risk for its duration and raises it
  afterwards, when the backlog lands at once. A narrower alternative is a deploy freeze for risky systems
  with flags still available, and Argo CD sync windows (E8) to enforce it with a manual override.
- **Making a deploy boring:** small changes; one artefact promoted by digest (E6); automated, identical
  deploys to every environment; readiness and progressive delivery (E9) with automated abort; flags to
  separate release; observability that shows a regression within minutes; a tested rollback path; and
  deploys during working hours by the people who wrote the change.

### DORA metrics, and how they are gamed (computed in the lab; definitions from documentation)

DORA's guide lists five software delivery metrics in two groups. Throughput: change lead time (from
commit to version control to running in production), deployment frequency, and failed deployment recovery
time (formerly time to restore; renamed and redefined in 2023). Instability: change fail rate (the share
of deployments that need immediate intervention) and deployment rework rate (the share of deployments
that are unplanned and caused by a production incident; added in 2024).

The lab built a 12-change history in Git (first commit, merge, and an annotated deploy tag per change, with
fixed timestamps; changes 4 and 9 failed and took 3 h and 1 h to restore) and computed the metrics from
the Git timestamps and tags.

| Definition | Deploys per day | Lead time (median) | Change fail rate | Recovery (median) |
|---|---|---|---|---|
| Honest: commit to deploy, every failure counted | 2.1 | 4.0 h | 17% | 2.0 h |
| Each deploy split into three (two no-op redeploys) | 6.4 | 4.0 h | 6% | 2.0 h |
| Lead time measured from merge instead of first commit | 2.1 | 1.0 h | 17% | 2.0 h |
| Failure 4 relabelled "not a deployment failure" | 2.1 | 4.0 h | 8% | 1.0 h |

Same work, same incidents, very different scorecards. DORA's own guide warns about exactly this: Goodhart's
law when metrics become targets, comparing disparate teams, and using them for competition; it says the
metrics apply at the application or service level. Use them to see a team's trend and find its
constraint, compute them from systems (Git, the deploy pipeline, the incident tracker) rather than
self-report, keep the definitions fixed, and never rank individuals with them.

## Hands-on

```bash
bash labs/13-gitops-argocd/run-e10.sh          # about 5 minutes; needs Docker, kind, Git and Python
KEEP=1 bash labs/13-gitops-argocd/run-e10.sh   # keep the kind cluster e10
```

Commands the lab ran:

```bash
git merge --no-ff rename; git merge --no-ff invoice; sh ci.sh            # each branch green, main red
git checkout -b queue-tmp; git merge --no-ff invoice; sh ci.sh            # what a merge queue tests
kubectl patch configmap flags --type merge -p '{"data":{"checkout":"on","checkout_env":"on"}}'
kubectl exec POD -- cat /flags/checkout;  kubectl rollout restart deploy/shop
kubectl get deploy shop -o jsonpath='{.status.conditions[?(@.type=="Progressing")].reason}'
kubectl rollout undo deploy/shop;  kubectl rollout history deploy/shop
GIT_COMMITTER_DATE="@$T" git tag -a deploy-N -m "deployed; failed=yes restore_s=10800"
git for-each-ref --format='%(refname:short) %(taggerdate:unix) %(contents:subject)' refs/tags
```

Break-it exercises (predict first):

1. Give branch B a textual conflict with A as well. Does the conflict make the problem easier or harder to
   miss?
2. Mount the flags ConfigMap with `subPath`. Does the file still update?
3. Set `maxUnavailable: 1` and repeat case a). How many errors does the client see now?
4. Add a `minReadySeconds: 30` to case b). Does it help, and what would?
5. Compute deployment rework rate for the lab's history: which deploys were unplanned?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Main is red right after two green pull requests merged | Semantic skew: each tested against an old main | Both PRs' checks green; main's first failing commit is the second merge | Merge queue or merge train; require up-to-date branches |
| A flag change reaches some users but not others for a minute | Each pod's mounted ConfigMap refreshes on its own schedule | Pods disagree on the file's content | An in-process flag SDK with streaming updates; or accept the delay |
| A flag change "did nothing" | The flag is an environment variable (or a `subPath` mount) | `kubectl exec POD -- env` shows the old value | Restart, or read flags from a mounted file or a flag service |
| A rollout hangs, nothing pages | Version never becomes ready; Kubernetes only sets `ProgressDeadlineExceeded` (default after 600 s) | `kubectl rollout status` times out; the condition | Alert on the condition; shorter deadline; progressive delivery with automatic abort |
| Rollout succeeded, errors spiked | The version passes readiness but is wrong | Error rate by version; the new ReplicaSet's age | Canary with metric analysis (E9); rollback |
| `rollout undo` says "no rollout history found" | `revisionHistoryLimit: 0`, or the old ReplicaSets were cleaned up | `kubectl get rs` | Keep history; under GitOps revert the commit |
| Rollback re-broke things | Data or contracts moved on (migration, new message format) | Errors on old version after rollback | Roll forward; expand-and-contract (E11) |
| DORA numbers improve, incidents do not | Definitions changed: split deploys, lead time from merge, failures relabelled | Raw deploy and incident logs | Fixed definitions, computed from systems |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Trunk-based, short branches | Small merges, little skew, continuous integration in fact | Needs flags for unfinished work, fast CI, review discipline |
| Long-lived feature branches | Isolation while building | Integration pain and skew at the end; hides risk |
| Merge queue | Main stays green under concurrency | Queue latency, CI cost |
| Flags in ConfigMaps | No extra service | Per-pod lag; env vars need restarts; no targeting |
| Flag service and SDK | Instant, targeted, auditable releases | Another dependency; flag debt |
| Rollback | Fast, known-good | Unsafe after incompatible data or contract changes |
| Roll forward | Fixes the cause | Slower; a second change under pressure |
| Release trains | Predictable for coordination | Batching |
| Change freezes | Fewer changes during a peak | Bigger, riskier batches afterwards |

## Production concerns

- **Protect main:** required checks, a merge queue, CODEOWNERS for risky paths, and fast CI (a slow
  queue pushes people back to big batches).
- **Flags:** a flag service or SDK for anything user-facing, with owners, expiry dates and cleanup; test
  both sides of a flag; kill switches for risky dependencies.
- **Rollouts:** readiness that checks the app can serve, `maxUnavailable: 0` for capacity-sensitive
  services, a progress deadline you alert on, keep revision history, and progressive delivery with
  automatic abort (E9) for anything user-facing.
- **Rollback readiness:** the previous artefact still available by digest (E7 retention), backward
  compatible migrations (E11), a documented "revert the commit" path under GitOps, and practice.
- **Metrics:** DORA from pipeline and incident data, per service, trends not targets, alongside
  reliability (SLOs, G) so speed is not bought with outages.

## Common misconceptions

- **"Green branch, green main."** Two green branches merged cleanly and main failed.
- **"No merge conflict means no conflict."** Git compares text; the conflict was semantic.
- **"Changing the ConfigMap changes the flag."** Only for a mounted file, pod by pod over about a minute;
  the env var needed a restart.
- **"Kubernetes rolls back a failed rollout."** It reported `ProgressDeadlineExceeded` and kept v2 in the
  spec.
- **"Readiness probes stop bad releases."** The failing v3 passed readiness and served errors.
- **"More deploys means better."** Splitting each deploy into three tripled deployment frequency with no
  extra value.

## Interview section

### Say it out loud (about 60 seconds)

> Trunk-based development keeps every change small and integrated within hours, which is what makes
> continuous delivery safe. Green branches are not enough: in a lab, two pull requests that each passed CI
> merged without a conflict and broke main, because one renamed a function the other called; a merge queue
> that tests the merged result rejected the second. Deploy and release are separate: unfinished work ships
> dark behind flags, and a flag change should not need a deploy; a ConfigMap file reached the three pods
> over a minute, and an environment variable needed a restart, which is why real flag systems evaluate in
> process. On Kubernetes, readiness with maxUnavailable zero protected users from a version that never
> started, but nothing rolled it back; a version that passed readiness and returned errors completed in two
> seconds and failed requests until rollback, which is why canaries with metric analysis matter. I roll back
> when the old version is known good and compatible, and roll forward otherwise. DORA measures throughput
> and instability per service; in the lab the same history looked three times better by splitting deploys,
> so I keep definitions fixed and never use them as targets.

### Fundamental

**Q1. Why trunk-based development?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Batch size and integration risk.

**Strong answer.** Integration problems grow with the time branches live apart. Trunk-based development
merges small changes into main at least daily (DORA describes branches lasting hours and three or fewer
active branches), so conflicts and semantic breaks are small and found early, main stays releasable,
and every deploy carries little. Unfinished work is merged but hidden behind flags. It needs fast CI,
review that keeps up, and protection of main. In a lab, the risk was visible even at small scale: two
green branches merged cleanly and broke main; a merge queue that tests the merged result caught it.

**Follow-ups.** *What about GitFlow?* Long-lived develop and release branches suit versioned, shipped
software with several supported versions, not a continuously deployed service. *How do you review
quickly?* Small pull requests, pairing, and automation for the mechanical checks.

</details>

**Q2. What is the difference between deploy and release?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Feature flags as a release mechanism and their mechanics.

**Strong answer.** Deploy puts a new version into production; release exposes behaviour to users.
Separating them lets you deploy often and release when ready, to a percentage or a cohort, and turn it
off without a deploy. How the flag reaches the code matters: in a lab, a flag in a mounted ConfigMap file
reached the three pods at different times over about a minute, and the same value as an environment
variable did not change until the pods were restarted. Flag services with in-process SDKs (OpenFeature is
the vendor-neutral API) update instantly and support targeting. Flags are debt: each needs an owner, an
expiry and tests for both states.

**Follow-ups.** *Kinds of flags?* Release, experiment, ops (kill switches) and permission toggles, with
different lifetimes. *Risk?* Untested combinations and dead code.

</details>

### Senior

**Q3. A deploy went bad. Do you roll back or roll forward?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Judgement under pressure and what rollback can and cannot do.

**Strong answer.** Whichever restores service fastest with the least new risk. Rollback is usually first
when the previous version is known good and nothing incompatible has happened: on Kubernetes `rollout
undo` is just a rollout to the previous ReplicaSet (under two seconds in a lab), it needs revision history
(with `revisionHistoryLimit: 0` the lab got "no rollout history found"), and under GitOps it must be a
revert commit or the controller re-applies the bad version. Roll forward when the fix is small and the
pipeline is fast, or when rolling back is unsafe because data or contracts changed (a migration's contract
step, a new message format). Neither undoes data the bad version wrote, so you also assess data repair.

**Follow-ups.** *Does Kubernetes roll back for you?* No: a stalled rollout gets `ProgressDeadlineExceeded`
(600 s by default) and stays; Argo Rollouts or a pipeline has to act. *How fast could you have caught it?*
In the lab the bad-but-ready version failed requests from about 2 s after the apply until the undo
finished; a canary limits that to a slice of traffic.

</details>

**Q4. How do you make deploys boring?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** A system view of release safety.

**Strong answer.** Make every deploy small, identical and reversible. Small: trunk-based, a merge queue
so main stays green. Identical: one artefact by digest through automated pipelines and GitOps. Safe to
start: readiness probes and `maxUnavailable: 0`, so a version that cannot start never takes traffic (in a
lab, zero errors while the rollout stalled), with an alert on the progress deadline. Safe when wrong:
progressive delivery with metric analysis and automatic abort, because a version that passes readiness
can still fail every request (it did in the lab, until rollback). Release separately with flags. Make
regressions visible within minutes, keep a tested rollback path, and deploy in working hours.

**Follow-ups.** *Change freezes?* They batch changes and raise risk afterwards; prefer targeted deploy
freezes with sync windows and flags. *What do you measure?* DORA's throughput and instability metrics per
service, as trends.

</details>

### Staff

**Q5. Leadership wants DORA metrics on a dashboard for every team. What do you do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Metrics design, incentives and organisational judgement.

**Strong answer.** Agree with the goal of seeing delivery, push back on ranking. Define the five metrics
precisely (change lead time from commit to production, deployment frequency, failed deployment recovery
time, change fail rate, deployment rework rate), compute them from systems (Git, the deploy pipeline,
the incident tracker), per service, and show trends. Explain gaming with evidence: in a lab, the same
history tripled its deployment frequency by splitting deploys, cut lead time to a quarter by measuring
from merge, and halved recovery time by relabelling one failure. DORA's guide warns against using the
metrics as goals, comparing disparate teams or competing. Use them to find each team's constraint, pair
them with reliability (SLOs) and developer experience measures, and change definitions only with a note
on the dashboard.

**Follow-ups.** *What counts as a deployment failure?* Anything needing immediate intervention (rollback,
hotfix, flag-off for an incident), decided in the incident review, not by the team being measured. *What
if a team deploys monthly by necessity?* Compare it with itself over time.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Merge skew (measured, Git) | two green branches, clean merges, main red (`AttributeError`); testing the merged result rejected the second |
| Merge queue (documentation) | tests base + PRs ahead on a temporary branch (`merge_group`); a failing PR is removed and the group rebuilt |
| Trunk-based (DORA) | merge at least daily; branches last hours; three or fewer active branches; no code freezes |
| Flags (measured) | mounted ConfigMap file: pods updated at different times within about a minute; env var: only after restart |
| Flag kinds (Hodgson, on martinfowler.com) | release, experiment, ops, permission |
| Stalled rollout (measured) | `ProgressDeadlineExceeded` at the deadline (default 600 s); no automatic rollback; with `maxUnavailable: 0` zero errors |
| Bad-but-ready rollout (measured) | completed in under 2 s, failed requests until `rollout undo` |
| Rollback (measured) | `rollout undo` under 2 s; needs history (`revisionHistoryLimit` default 10; at 0 "no rollout history found") |
| DORA (documentation) | throughput: change lead time, deployment frequency, failed deployment recovery time; instability: change fail rate, deployment rework rate (2024) |
| Gaming (computed) | split deploys 2.1 to 6.4 per day and 17% to 6% fail rate; lead time from merge 4.0 to 1.0 h; relabelled failure 2.0 to 1.0 h recovery |

## Self-check

<details markdown="1"><summary>1. Why did main break when both branches passed CI and merged without conflicts?</summary>

Each branch was tested against the main it was cut from. A renamed `price()` and a new caller of `price()`
touched different files, so Git saw no conflict, but the merged code called a function that no longer
existed. Testing the merged result, as a merge queue does, caught it.

</details>

<details markdown="1"><summary>2. Why did the env-var flag not change, and why did the file flag change unevenly?</summary>

Environment variables are read when the container starts, so only a restart picked up the new value. A
mounted ConfigMap is refreshed by each pod's kubelet on its own schedule, so the three pods saw the new
file at different times over about a minute.

</details>

<details markdown="1"><summary>3. During the stalled rollout, why did users see no errors, and what did Kubernetes do about it?</summary>

With `maxUnavailable: 0`, the old pods stayed until new ones were ready, and the new pod never became
ready, so it never received traffic. Kubernetes set `Progressing=False` with `ProgressDeadlineExceeded` at
the deadline and did nothing else; the spec still said v2 until `rollout undo`.

</details>

<details markdown="1"><summary>4. What made the v3 rollout dangerous, and what would have limited it?</summary>

It passed readiness, so the rollout completed in under two seconds and every request it served failed
until rollback. A canary with metric analysis and automatic abort would have limited it to a slice of
traffic for a short time.

</details>

<details markdown="1"><summary>5. Give three ways to make the DORA numbers look better without improving anything.</summary>

Split each deploy into several (frequency up, fail rate down), measure lead time from merge instead of
first commit, and relabel failures as something other than deployment failures (fail rate and recovery
time down). The lab showed all three on the same history.

</details>

## Sources

- DORA: software delivery metrics guide; metrics history (2023 rename, 2024 rework rate); trunk-based
  development capability. <https://dora.dev/guides/dora-metrics/>,
  <https://dora.dev/insights/dora-metrics-history>, <https://dora.dev/capabilities/trunk-based-development/>
- GitHub Docs: managing a merge queue. <https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/configuring-pull-request-merges/managing-a-merge-queue>
- GitLab Docs: merge trains. <https://docs.gitlab.com/ci/pipelines/merge_trains/>
- Kubernetes docs: Deployments (progress deadline, revision history, rollback); ConfigMaps (mounted
  updates, environment variables). <https://kubernetes.io/docs/concepts/workloads/controllers/deployment/>,
  <https://kubernetes.io/docs/concepts/configuration/configmap/>
- OpenFeature. <https://openfeature.dev/>
- Pete Hodgson, "Feature Toggles (aka Feature Flags)", martinfowler.com (2017). <https://martinfowler.com/articles/feature-toggles.html>
