# E10 Trunk-based development and release safety

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-24
**Prerequisites:** [E6](06-cicd-architecture.md) (pipelines, build once), [E8](08-gitops-argocd-flux.md)
(GitOps, sync windows), [C10](../03-kubernetes/10-workloads.md) (Deployments and rollouts). Canary analysis
and blue/green with Argo Rollouts are E9; schema changes during a release are E11.

**Progress**

- [ ] I can explain why trunk-based development with short-lived branches reduces risk, and what a merge queue adds
- [ ] I can separate deploy from release with feature flags, and say how a flag change reaches running code
- [ ] I can predict what a Kubernetes rollout does with a version that never becomes ready, and with one that is ready but wrong
- [ ] I can choose between rollback and roll-forward, and say what neither can undo
- [ ] I can define the DORA metrics and show how each is gamed
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

A large share of outages follow a change, and much of the pain comes from batching: long-lived branches
that merge in big pieces, release days that ship weeks of work at once, freezes that pile changes up behind
them. Trunk-based development, feature flags and automated, reversible rollouts all aim at the same thing:
many small changes, each easy to test, easy to see and easy to undo, so that a deploy is boring.
Interviewers ask "why trunk-based?", "how do you make a deploy boring?" and "what are the DORA metrics,
and how do they get gamed?". The lab measures the mechanisms behind the answers: a merge that breaks main
although both branches were green, how a flag change reaches running pods, what Kubernetes does (and does
not do) with a bad version, and how delivery metrics move when you change their definitions.

## Mental model

```text
 integrate      trunk (main) is always releasable; branches live hours, not weeks; every merge is tested
                as the merged result on the latest main (merge queue), not as the branch saw it
 deploy         put a new version into production (an artefact, by digest, E6): frequent, automated, reversible
 release        expose behaviour to users: a flag flip, a percentage, a cohort; independent of deploy
 detect         readiness keeps pods that fail their probe out of traffic; metrics gate the rollout (canary, E9)
 recover        roll back (previous version) or roll forward (a fix); neither undoes data changes (E11)
 measure        DORA: change lead time, deployment frequency, failed deployment recovery time (throughput);
                change fail rate, deployment rework rate (instability); per service, as trends, not targets
```

## How it actually works

### The lab

The lab script ([lab page](../labs/gitops.md), `run-e10.sh` in `labs/13-gitops-argocd`) uses plain Git with
a two-file Python project and a one-line "CI" (run every `test_*.py`), and a one-node kind cluster (server
v1.37.0) running a busybox `httpd` with a CGI script as the application: `MODE=ok` answers
`version=vN file-flag=... env-flag=...`, `MODE=fail` answers HTTP 500, and `MODE=unready` never creates
`/ready.html`, the static file the readiness probe checks by default. A client pod calls the Service about
five times a second and logs each answer with a timestamp to the second, from its own clock. Images are
preloaded and the app starts instantly, so rollouts take seconds; real ones take as long as image pulls and
start-up. Figures are from runs 8 and 9 of the script, which passed 4 of 4 checks each. Runs 1 to 3 found
bugs in the script; runs 4 and 5 passed, then a review added the controls below (`maxUnavailable: 1`, a
probe on the app endpoint, a roll-forward from the broken version, per-pod flag timing, defaults read from
a Deployment that sets none, computed recovery and rework rate); the lab page lists what each run taught.

### A merge that breaks main although both branches were green (measured, Git)

Branch A renamed `price()` to `gross_price()` and updated every caller on main. Branch B, cut from the
same main, added `invoice.py`, a new caller of `price()`.

| Step | Result |
|---|---|
| CI on branch A, CI on branch B | both exit 0 |
| Merge A, then merge B, into main | both `git merge` exit 0, no conflicted files |
| CI on main | exit 1: `AttributeError: module 'pricing' has no attribute 'price'` |
| Simulated merge queue (one temporary branch): main-with-A plus B, tested before B lands | exit 1, so B is rejected and main is left at A |

Git merges text, not meaning: two changes that touch different files never conflict, however much they
depend on each other. GitHub runs `pull_request` checks on a test merge with the base branch (the
`refs/pull/N/merge` ref), but as the base was when the checks ran; when main moves afterwards, the result
is stale. "Require branches to be up to date" closes the gap by forcing a rebase and a rerun, which
serialises everyone. A merge queue (GitHub) or merge train (GitLab) automates it: each queued change is
tested on a temporary branch made of the latest base plus the changes ahead of it (GitHub's `merge_group`
event, branches named `gh-readonly-queue/...`), and a failure removes that change and rebuilds the groups
behind it. The lab simulated one step of that, with a group of one; it does not show the queue's real
advantage, which is testing several changes speculatively and in batches (build concurrency 1 to 100 on
GitHub) so throughput stays high. One trap: workflows must trigger on `merge_group` as well as
`pull_request`, or required checks never report and nothing merges.

The longer branches live, the more skew piles up, which is the practical argument for trunk-based
development: DORA's capability page describes merging into trunk at least daily, branches that last no
more than a few hours, three or fewer active branches, no code freezes, and fast, synchronous review.
Stacked pull requests (small dependent changes reviewed in order) keep changes small when a feature is
large. Products that support several released versions still keep release branches, cut from trunk, with
fixes made on trunk and cherry-picked to them, and version numbers (semantic versioning) that tell users
what changed.

### Feature flags: deploy is not release (measured, kind)

The same ConfigMap fed the app twice: as a mounted file (`/flags/checkout`) and as an environment variable
(`CHECKOUT_ENV`, by `configMapKeyRef`). The lab changed both keys to `on` and then read the file in each
pod with `kubectl exec`, one pod after another (so each time can be late by one round of reads).

| After the ConfigMap change | Result (runs 8 and 9) |
|---|---|
| The three pods reading the mounted file | saw `on` at +1.4 s, +60.3 s, +73.1 s in run 8; +0.7 s, +76.2 s, +82.2 s in run 9 |
| Through the Service | answers were mixed `on` and `off`; the last `off` came at +72 to +82 s |
| Six answers, then 30 s later | `file-flag=on env-flag=off`: the env var did not change |
| `kubectl rollout restart` (1.6 to 1.8 s) | `file-flag=on env-flag=on` |

That is the Kubernetes mechanism behind flags held in ConfigMaps. A mounted ConfigMap is refreshed by the
kubelet for each pod on that pod's own sync schedule (the ConfigMap page describes the delay as the kubelet
sync period plus cache propagation), so on one node with three pods the replicas disagreed for over a
minute. A `subPath` mount never updates. An environment variable is read once at container start, so
changing it is a deploy. ConfigMaps can also be marked `immutable`, which is the right choice for
configuration that should change only with a rollout.

Flag systems avoid these problems with an SDK and a provider (documentation): OpenFeature is the
vendor-neutral evaluation API, and depending on the provider, flags are evaluated in process from
configuration that is streamed or polled, or by a remote call; either way, a change reaches every
replica quickly, can target users or percentages, and is audited. The SDK needs safe defaults for when the
flag service is unreachable. Pete Hodgson's taxonomy (on martinfowler.com) is the useful interview
vocabulary: release toggles (hide unfinished work; days to weeks), experiment toggles (A/B cohorts), ops
toggles (kill switches, load shedding) and permissioning toggles (entitlements, long-lived). Flags are
debt: each needs an owner and an expiry, both states need tests, and an old flag reused for new behaviour
is how dead code comes back to life.

### Rollouts that go wrong, rollback and roll-forward (measured, kind)

`shop` had 3 replicas and a readiness probe every second; each case was rolled back before the next.

| Case | Result (runs 8 and 9) |
|---|---|
| Defaults on a Deployment that sets none of these fields | `progressDeadlineSeconds` 600, `revisionHistoryLimit` 10, `maxSurge`/`maxUnavailable` 25%/25% |
| a) v2 never ready; `maxSurge: 1`, `maxUnavailable: 0`, deadline 30 s | `Progressing=False`, `ProgressDeadlineExceeded` after 29.4 to 31.3 s; `kubectl rollout status` exit 1 (`error: deployment "shop" exceeded its progress deadline`); 10 s later the spec still said v2; pods one `0/1`, three `1/1` |
| Traffic during a) and its undo | 204 to 214 requests, **0 errors**, all answered by v1; undo complete in 0.2 s |
| a2) the same with `maxUnavailable: 1` | pods three `0/1`, three `1/1`: one old pod was removed at once and two new ones started; ready replicas 2; 155 to 156 requests, **0 errors** |
| b) v3 passes its probe (the static file) but the app returns 500 | rollout complete in 1.7 to 1.8 s; undo started after a fixed 5 s wait and completed in 1.8 s |
| Traffic during b) and its undo | 63 to 64 requests, **34 to 37 errors** (every request in that time), from +1 s to +8 to +9 s after the apply |
| b2) the same v3 with the probe on `/cgi-bin/app` | stalled at the deadline with 3 ready, 1 updated; 156 to 161 requests, **0 errors** |
| c) v3 again, then a fixed v4 applied over it after 5 s (roll forward) | v4 complete in 1.7 to 1.8 s; 63 requests, 33 to 34 errors, from +2 s to +8 to +9 s |
| Revisions afterwards | `rollout history` `1 5 9 10 11 12`; ReplicaSets `1=v1 5=v2 9=v3 10=v1 11=v3 12=v4` |
| d) `revisionHistoryLimit: 0`, then `kubectl rollout undo` | one ReplicaSet left; `error: no rollout history found for deployment "nohist"` |

The lessons, in the order an interviewer probes them:

- **Readiness is what kept users safe from v2,** not the surge settings. A pod that is not ready is not in
  the Service's endpoints, so with `maxUnavailable: 0` or `1` no request reached v2. What
  `maxUnavailable` decides is capacity during the rollout: with 1, two old pods carried all the traffic
  until the undo. For three replicas the API defaults (25%/25%) already mean one extra and none removed: the Deployment docs round surge up and unavailable down.
- **Kubernetes reports, it does not roll back.** At the deadline the Deployment gets
  `ProgressDeadlineExceeded` and `kubectl rollout status` exits 1, which is what a pipeline should gate on;
  with the default 600 s deadline that takes ten minutes. Rolling back is someone else's job: a person, the
  pipeline, or Argo Rollouts (E9).
- **Readiness catches only what it probes.** With the probe on a static file, v3 counted as ready, the
  rollout completed in under two seconds, and every request failed until the undo; with the probe on the
  app endpoint, the same version stalled with zero errors. Point readiness at something that exercises the
  serving path, but expect logic errors, partial failures and slow degradation to pass any probe; that is
  what canaries with metric analysis are for. Nothing in the lab detected v3: the 5 s before the undo was a
  fixed wait, so the error window is simply rollout time plus reaction time plus undo time.
- **Undo is a rollout.** `rollout undo` copies the previous ReplicaSet's pod template back into the
  Deployment (only the template, not replicas or strategy) and rolls it out, so it is as fast as any
  rollout; the old template gets a new revision number, which is why the history above has gaps. It needs
  the old ReplicaSet to exist: with no history there is nothing to undo. Under GitOps the controller would
  re-apply the bad version from Git, so the rollback is a revert commit (E8).
- **Roll forward was as fast here** (33 to 34 errors, versus 34 to 37 for the undo), because the fix was ready
  and the rollout instant; in a real incident writing, reviewing and building the fix is the slow part.

**Rollback or roll-forward?** Roll back when the previous version is known good and nothing incompatible
has happened since (schema, message formats, external contracts); it is usually the fastest way to stop
the bleeding. Roll forward when the fix is small and the pipeline is fast, or when rolling back is unsafe
because data or contracts have moved on: after an expand-and-contract migration's contract step, the old
version may not work at all (E11). Neither undoes data written by the bad version. The deciding question
is "what restores service fastest with the least new risk?".

### Release trains, freezes, approvals and making deploys boring (documentation)

- **Release trains** ship whatever is ready on a fixed schedule (mobile apps, regulated products); they
  make coordination predictable but batch changes. With trunk-based development, the train is cut from
  trunk and unfinished work rides dark behind flags.
- **Change freezes:** DORA's trunk-based guidance says no code freezes. The trade-off: a freeze lowers
  change risk for its duration and raises it afterwards, when the backlog lands at once. A narrower
  alternative is a deploy freeze for the riskiest systems, enforced with Argo CD sync windows (E8) and a
  manual override, with flags still usable.
- **Change approval:** DORA's capability page on streamlining change approval reports that heavyweight
  approval by people outside the team (a change advisory board) hurts delivery performance and found no
  evidence that it lowers change fail rates; it recommends peer review for segregation of duties, with
  automated checks and the audit trail from Git and the pipeline, and leaves the board a role in improving
  the process rather than approving each change.
- **Error budgets:** an SLO's error budget (G) is a better release gate than the calendar: when the
  budget is spent, the policy shifts effort from features to reliability.
- **Making a deploy boring:** small changes; one artefact promoted by digest (E6); automated, identical
  deploys to every environment; readiness that exercises the serving path; progressive delivery with
  automatic abort (E9); flags to separate release; observability that shows a regression within minutes;
  a tested rollback path; and deploys in working hours, owned by the people who wrote the change.

### DORA metrics, and how they are gamed (definitions from documentation; computed on a synthetic history)

DORA's guide lists five software delivery metrics in two groups. Throughput: change lead time (from
commit to version control to running in production), deployment frequency, and failed deployment recovery
time. Instability: change fail rate (the share of deployments that need immediate intervention) and
deployment rework rate (the share of deployments that are unplanned and caused by a production incident).
The metrics history page records the changes: in 2023 time to restore was renamed failed deployment
recovery time and narrowed to failures caused by a change (not, say, a provider outage); in 2024 rework
rate was added, and the throughput and instability grouping, with recovery time under throughput, dates
from then. Reliability (operational performance against goals) is measured alongside, not as one of the
five.

The lab built a synthetic history in Git: 12 changes, each a first commit, a merge 2 to 4 h later and a
planned deploy 1 h after the merge (an annotated tag `deploy-N`); deploys 4 and 9 failed and were each
fixed by an unplanned deploy (`fix-N`) 3 h and 1 h later. Every metric was computed from the commit and
tag timestamps; the gaming rows are worked arithmetic on the same history.

| Definition | Deploys per day | Lead time (median) | Change fail rate | Rework rate | Recovery (mean of two) |
|---|---|---|---|---|---|
| Honest: commit to deploy, every failure counted (14 deploys over 5.6 days) | 2.5 | 4.0 h | 14% | 14% | 2.0 h |
| Each planned deploy counted three times (two no-op redeploys) | 6.8 | 4.0 h | 5% | 5% | 2.0 h |
| Lead time from merge instead of first commit | 2.5 | 1.0 h | 14% | 14% | 2.0 h |
| Failure 4 relabelled "not a change failure" | 2.5 | 4.0 h | 7% | 14% | 1.0 h |

Same work, same incidents, very different scorecards; only rework rate, which counts the unplanned fix
deploys, still showed the relabelled failure. The numbers are illustrations of the definitions, not
findings about any team. DORA's guide warns about exactly this: Goodhart's law when metrics become
targets, comparing disparate teams, and using them for competition; it says the metrics apply at the
application or service level. Use them to see a team's trend and find its constraint, compute them from
systems (Git, the deploy pipeline, the incident tracker), keep the definitions fixed, and never rank
individuals with them. Broader developer-experience frameworks (SPACE, DevEx) cover what DORA does not:
satisfaction, collaboration and flow.

## Hands-on

```bash
bash labs/13-gitops-argocd/run-e10.sh          # about 8 minutes; needs Docker, kind, Git and Python
KEEP=1 bash labs/13-gitops-argocd/run-e10.sh   # keep the kind cluster e10
```

Commands the lab ran:

```bash
git merge --no-ff rename; git merge --no-ff invoice; sh ci.sh            # each branch green, main red
git reset --hard HEAD~1; git checkout -b queue-tmp; git merge --no-ff invoice; sh ci.sh   # what a merge queue tests
kubectl patch configmap flags --type merge -p '{"data":{"checkout":"on","checkout_env":"on"}}'
kubectl exec POD -- cat /flags/checkout;  kubectl rollout restart deploy/shop
kubectl get deploy shop -o jsonpath='{.status.conditions[?(@.type=="Progressing")].reason}'
kubectl rollout status deploy/shop --timeout=5s; echo $?                   # 1 after the deadline
kubectl rollout undo deploy/shop;  kubectl rollout history deploy/shop
GIT_COMMITTER_DATE="@$T" git tag -a fix-N -m "unplanned deploy restoring change N"
git for-each-ref --format='%(refname:short) %(taggerdate:unix) %(contents:subject)' refs/tags
```

Break-it exercises (predict first):

1. Give branch B a textual conflict with A as well. Does the conflict make the problem easier or harder to
   miss?
2. Mount the flags ConfigMap with `subPath`. Does the file still update?
3. Set `maxUnavailable: 2` in case a). How many pods serve during the stall, and what happens to latency
   under load?
4. Add `minReadySeconds: 30` to case b). Does it help, and what would?
5. In the synthetic history, make change 9's fix a rollback instead of a hotfix. Which metrics change?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Main is red right after two green pull requests merged | Semantic skew: each checked against an older main | Both PRs' checks green; main's first failing commit is the second merge | Merge queue or merge train; or require up-to-date branches |
| Merge queue enabled, nothing merges | Workflows do not run on `merge_group`, so required checks never report | Queue entries waiting on checks | Add `merge_group` to the workflow triggers |
| A flag change reaches some users but not others for a minute | Each pod's mounted ConfigMap refreshes on its own schedule | Pods disagree on the file's content | A flag SDK and provider; or accept the delay |
| A flag change "did nothing" | The flag is an environment variable (check `kubectl exec POD -- env`) or a `subPath` mount (check `cat` of the file) | Old value in the container | Restart, or read flags from a mounted directory or a flag service |
| A rollout hangs, nothing pages | Version never becomes ready; Kubernetes only sets `ProgressDeadlineExceeded` (default after 600 s) | `kubectl rollout status` exits 1; the condition | Gate the pipeline on rollout status; alert on the condition; progressive delivery with automatic abort |
| Rollout succeeded, errors spiked | The probe does not exercise the failing path | Error rate by version; the new ReplicaSet's age | Probe the serving path; canary with metric analysis (E9); rollback |
| `rollout undo` says "no rollout history found" | `revisionHistoryLimit: 0`, or the old ReplicaSets were cleaned up | `kubectl get rs` | Keep history; under GitOps revert the commit |
| Rollback re-broke things | Data or contracts moved on (migration, new message format) | Errors on the old version after rollback | Roll forward; expand-and-contract (E11) |
| DORA numbers improve, incidents do not | Definitions changed: counted deploys, lead time from merge, failures relabelled | Raw deploy and incident logs; rework rate | Fixed definitions, computed from systems |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Trunk-based, short branches | Small merges, little skew, continuous integration in fact | Needs flags for unfinished work, fast CI, review that keeps up |
| Long-lived feature branches | Isolation while building | Integration pain and skew at the end; hides risk |
| Merge queue | Main stays green under concurrency | Queue latency, CI cost |
| Require up-to-date branches | Simple | Serialises merges; rebase churn |
| Flags in ConfigMaps | No extra service | Per-pod lag; env vars need restarts; no targeting |
| Flag service and SDK | Fast, targeted, auditable releases | Another dependency; flag debt |
| `maxUnavailable: 0` | Full capacity during a rollout | Needs room for surge pods |
| Rollback | Fast, known-good | Unsafe after incompatible data or contract changes |
| Roll forward | Fixes the cause | Needs a ready fix; a second change under pressure |
| Release trains | Predictable for coordination | Batching |
| Change freezes | Fewer changes during a peak | Bigger, riskier batches afterwards |

## Production concerns

- **Protect main:** rulesets or branch protection with required checks, a merge queue, CODEOWNERS for
  risky paths, and fast CI (a slow queue pushes people back to big batches). In a monorepo, build and test
  only what a change affects, or the queue becomes the bottleneck.
- **Flags:** a flag service or SDK for anything user-facing, with owners, expiry dates and cleanup; test
  both sides of a flag; kill switches for risky dependencies, exercised before they are needed; safe
  defaults when the flag service is down.
- **Rollouts:** readiness that exercises the serving path, `maxUnavailable: 0` for capacity-sensitive
  services, a progress deadline the pipeline gates on, revision history kept, and progressive delivery
  with automatic abort (E9) for anything user-facing.
- **Rollback readiness:** the previous artefact still available by digest (E7 retention), backward
  compatible migrations (E11), a documented "revert the commit" path under GitOps, and practice.
- **Metrics:** DORA from pipeline and incident data, per service, trends not targets, alongside
  reliability (SLOs and error budgets, G) so speed is not bought with outages.

## Common misconceptions

- **"Green branch, green main."** Two green branches merged cleanly and main failed.
- **"No merge conflict means no conflict."** Git compares text; the conflict was semantic.
- **"Changing the ConfigMap changes the flag."** Only for a mounted file, pod by pod over more than a
  minute; the env var needed a restart.
- **"`maxUnavailable: 0` is what protects users from a bad version."** Readiness did: with
  `maxUnavailable: 1` there were still zero errors, only less capacity.
- **"Kubernetes rolls back a failed rollout."** It reported `ProgressDeadlineExceeded` and kept v2 in the
  spec.
- **"Readiness probes stop bad releases."** A probe on a static file passed a version that failed every
  request; it stops only what it checks.
- **"More deploys means better."** Counting each deploy three times nearly tripled deployment frequency
  with no extra value.

## Interview section

### Say it out loud (about 60 seconds)

> Trunk-based development keeps every change small and integrated within hours, which is what makes
> continuous delivery safe. Green branches are not enough: in a lab, two pull requests that each passed CI
> merged without a conflict and broke main, because one renamed a function the other called; testing the
> merged result on the latest main, as a merge queue does, rejected the second. Deploy and release are
> separate: unfinished work ships dark behind flags, and a flag change should not need a deploy; a
> ConfigMap file reached three pods over more than a minute, and an environment variable needed a restart,
> which is why flag systems use SDKs. On Kubernetes, readiness kept a version that never started out of
> traffic, but nothing rolled it back, and a version whose probe checked a static file completed in two
> seconds and failed every request until rollback; with the probe on the app endpoint it stalled safely.
> I roll back when the old version is known good and compatible, and roll forward otherwise. DORA measures
> throughput and instability per service; on a synthetic history the same work looked far better just by
> changing definitions, so I keep definitions fixed and never use them as targets.

### Fundamental

**Q1. Why trunk-based development?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Batch size and integration risk.

**Strong answer.** Integration problems grow with the time branches live apart. Trunk-based development
merges small changes into main at least daily (DORA describes branches lasting hours and three or fewer
active branches), so conflicts and semantic breaks are small and found early, main stays releasable, and
every deploy carries little. Unfinished work is merged but hidden behind flags. It needs fast CI, review
that keeps up and protection of main. The risk is visible even at small scale: in a lab, two green
branches merged cleanly and broke main; testing the merged result on the latest main caught it.

**Follow-ups.** *What about GitFlow?* Long-lived develop and release branches suit versioned, shipped
software with several supported versions, not a continuously deployed service; supported versions get
release branches cut from trunk, with fixes cherry-picked. *How do you review quickly?* Small and stacked
pull requests, synchronous review or pairing, and automation for the mechanical checks.

</details>

**Q2. What is the difference between deploy and release?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Feature flags as a release mechanism and their mechanics.

**Strong answer.** Deploy puts a new version into production; release exposes behaviour to users.
Separating them lets you deploy often and release when ready, to a percentage or a cohort, and turn it off
without a deploy. How the flag reaches the code matters: in a lab, a flag in a mounted ConfigMap file
reached the three pods at different times over more than a minute, and the same value as an environment
variable did not change until the pods were restarted. Flag systems use an SDK behind a vendor-neutral
API such as OpenFeature, with a provider that streams or polls configuration, so changes reach every
replica quickly and can target users. Flags are debt: each needs an owner, an expiry and tests for both
states.

**Follow-ups.** *Kinds of flags?* Release, experiment, ops (kill switches) and permissioning toggles, with
different lifetimes. *Risk?* Untested combinations, dead code, a reused old flag, and the flag service as a
dependency (safe defaults).

</details>

### Senior

**Q3. A deploy went bad. Do you roll back or roll forward?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Judgement under pressure and what rollback can and cannot do.

**Strong answer.** Whichever restores service fastest with the least new risk. Rollback is usually first
when the previous version is known good and nothing incompatible has happened: on Kubernetes `rollout
undo` copies the previous ReplicaSet's template back and rolls it out (under two seconds in a lab with a
preloaded image), it needs revision history (with `revisionHistoryLimit: 0` the lab got "no rollout
history found"), and under GitOps it must be a revert commit or the controller re-applies the bad version.
Roll forward when the fix is small and ready, or when rolling back is unsafe because data or contracts
changed (a migration's contract step, a new message format). Neither undoes data the bad version wrote,
so you also assess data repair.

**Follow-ups.** *Does Kubernetes roll back for you?* No: a stalled rollout gets `ProgressDeadlineExceeded`
(600 s by default) and `kubectl rollout status` exits 1; a pipeline or Argo Rollouts has to act. *How long
were users affected?* In the lab every request failed from about a second after the apply until the undo
completed, about seven to eight seconds, because the reaction was a fixed wait; a canary limits that to a
slice of traffic.

</details>

**Q4. How do you make deploys boring?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** A system view of release safety.

**Strong answer.** Make every deploy small, identical and reversible. Small: trunk-based, a merge queue so
main stays green. Identical: one artefact by digest through automated pipelines and GitOps. Safe to start:
readiness keeps a version that cannot start out of traffic (zero errors in a lab, whether
`maxUnavailable` was 0 or 1; the setting only changed capacity), and the pipeline gates on rollout
status. Safe when wrong: readiness catches only what it probes, so point it at the serving path (the lab's
broken version stalled safely once the probe hit the app endpoint) and use progressive delivery with
metric analysis and automatic abort for what probes cannot see. Release separately with flags. Make
regressions visible within minutes, keep a tested rollback path, and deploy in working hours.

**Follow-ups.** *Change freezes?* They batch changes and raise risk afterwards; prefer targeted deploy
freezes with sync windows and flags, and error-budget policies. *Change advisory boards?* DORA's research
found heavyweight external approval slows delivery without improving stability; peer review and automated
checks give the audit trail.

</details>

### Staff

**Q5. Leadership wants DORA metrics on a dashboard for every team. What do you do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Metrics design, incentives and organisational judgement.

**Strong answer.** Agree with the goal of seeing delivery, push back on ranking. Define the five metrics
precisely (change lead time from commit to production, deployment frequency, failed deployment recovery
time, change fail rate, deployment rework rate), compute them from systems (Git, the deploy pipeline,
the incident tracker), per service, and show trends. Show how definitions move the numbers: on a
synthetic history in a lab, counting each deploy three times took deployment frequency from 2.5 to 6.8 a
day and change fail rate from 14% to 5%, measuring from merge cut lead time from 4 h to 1 h, and
relabelling one failure halved recovery time, while rework rate still showed the unplanned fix. DORA's
guide warns against using the metrics as goals, comparing disparate teams or competing. Use them to find
each team's constraint, pair them with reliability (SLOs) and developer-experience measures (SPACE,
DevEx), and change definitions only with a note on the dashboard.

**Follow-ups.** *What counts as a deployment failure?* Anything needing immediate intervention (rollback,
hotfix, flag-off for an incident) caused by the change, decided in the incident review, not by the team
being measured. *What if a team deploys monthly by necessity?* Compare it with itself over time.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Merge skew (measured, Git) | two green branches, clean merges, main red (`AttributeError`); testing the merged result on the latest main rejected the second |
| Merge queue (documentation) | tests base + changes ahead on a temporary branch (`merge_group`); a failing change is removed and the groups rebuilt; workflows must trigger on `merge_group` |
| Trunk-based (DORA) | merge at least daily; branches last hours; three or fewer active branches; no code freezes |
| Flags (measured) | mounted ConfigMap file: pods updated at different times over more than a minute; env var: only after restart; `subPath` never updates |
| Flag kinds (Hodgson, on martinfowler.com) | release, experiment, ops, permissioning |
| Stalled rollout (measured) | readiness kept it out of traffic (0 errors with `maxUnavailable` 0 or 1); `ProgressDeadlineExceeded` at the deadline (default 600 s), `rollout status` exit 1; no automatic rollback |
| Ready-but-wrong (measured) | probe on a static file: complete in under 2 s, every request failed until undo; probe on the app endpoint: stalled, 0 errors |
| Rollback (measured) | `rollout undo` under 2 s with a preloaded image; renumbers revisions; needs history (`revisionHistoryLimit` default 10; at 0 "no rollout history found") |
| DORA (documentation) | throughput: change lead time, deployment frequency, failed deployment recovery time; instability: change fail rate, deployment rework rate (2024) |
| Gaming (computed, synthetic) | counting deploys thrice 2.5 to 6.8/day and 14% to 5% fail; lead time from merge 4 h to 1 h; a relabelled failure halves recovery, rework rate still shows it |

## Self-check

<details markdown="1"><summary>1. Why did main break when both branches passed CI and merged without conflicts?</summary>

Each branch was checked against the main it was cut from. A renamed `price()` and a new caller of
`price()` touched different files, so Git saw no conflict, but the merged code called a function that no
longer existed. Testing the merged result on the latest main, as a merge queue does, caught it.

</details>

<details markdown="1"><summary>2. Why did the env-var flag not change, and why did the file flag change unevenly?</summary>

Environment variables are read when the container starts, so only a restart picked up the new value. A
mounted ConfigMap is refreshed by the kubelet for each pod on that pod's own schedule, so the three pods
saw the new file at different times over more than a minute, and answers through the Service were mixed
until the last one updated.

</details>

<details markdown="1"><summary>3. During the stalled rollout, why did users see no errors, and what did maxUnavailable change?</summary>

The new pod never passed readiness, so it was never in the Service's endpoints and received no traffic.
That held with `maxUnavailable: 0` and with 1; with 1, one old pod was removed at once, so two pods carried
all the traffic. Kubernetes set `ProgressDeadlineExceeded` at the deadline and did nothing else.

</details>

<details markdown="1"><summary>4. What made the v3 rollout dangerous, and what would have limited it?</summary>

Its readiness probe checked a static file, so it counted as ready, the rollout completed in under two
seconds, and every request failed until rollback. A probe on the app endpoint made the same version stall
with no errors; a canary with metric analysis covers what no probe sees.

</details>

<details markdown="1"><summary>5. Give three ways to make the DORA numbers look better without improving anything.</summary>

Count each deploy several times (frequency up, fail and rework rates down), measure lead time from merge
instead of first commit, and relabel failures as something other than change failures (fail rate and
recovery time down). On the lab's synthetic history all three worked; rework rate still showed the
relabelled failure's unplanned fix.

</details>

## Sources

- DORA: software delivery metrics guide; metrics history (2023 rename, 2024 rework rate and grouping);
  trunk-based development capability; streamlining change approval capability.
  <https://dora.dev/guides/dora-metrics/>, <https://dora.dev/insights/dora-metrics-history>,
  <https://dora.dev/capabilities/trunk-based-development/>,
  <https://dora.dev/capabilities/streamlining-change-approval/>
- GitHub Docs: managing a merge queue; events that trigger workflows (`pull_request` merge ref,
  `merge_group`). <https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/configuring-pull-request-merges/managing-a-merge-queue>,
  <https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows>
- GitLab Docs: merge trains. <https://docs.gitlab.com/ci/pipelines/merge_trains/>
- Kubernetes docs: Deployments (strategy defaults, progress deadline, revision history, rollback);
  ConfigMaps (mounted updates, environment variables, `subPath`, immutable).
  <https://kubernetes.io/docs/concepts/workloads/controllers/deployment/>,
  <https://kubernetes.io/docs/concepts/configuration/configmap/>
- OpenFeature. <https://openfeature.dev/>
- Pete Hodgson, "Feature Toggles (aka Feature Flags)", martinfowler.com (2017).
  <https://martinfowler.com/articles/feature-toggles.html>
