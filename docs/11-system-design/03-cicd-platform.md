# K3 Design: a CI/CD platform for 1,000 engineers

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [K0](00-method-and-rubric.md) (the method); [E6](../05-iac-cicd-gitops/06-cicd-architecture.md)
(pipeline architecture, measured); [E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md) (runners, caching,
artefacts, measured); [E10](../05-iac-cicd-gitops/10-trunk-based-release-safety.md) (release safety, DORA);
[A18](../01-foundations/18-numbers.md) (queueing).

**Progress**

- [ ] I can run prompt SD-07 ("a CI/CD platform for 1,000 engineers") in 45 minutes with K0's structure
- [ ] I can size a runner fleet from pipelines a day, job length and the working-day peak
- [ ] I can compare static pools, autoscaling from zero and warm pools by queue time and runner-hours
- [ ] I can name what isolates builds from each other and what makes the pipeline itself trustworthy
- [ ] I ran the lab and can explain every PASS line

## Why this exists

CI/CD is the platform every engineer touches several times a day. When it is slow, everyone waits. When it is down,
nobody ships. When it is compromised, an attacker can ship for you. The design questions are capacity, speed, trust
and change. Capacity: enough runners at peak without paying for idle ones at night. Speed: caches and parallelism.
Trust: isolated builds, short-lived credentials, signed artefacts. Change: safe rollout to production. E6 and E7
measured the mechanics of pipelines, runners and caches. This chapter works prompt SD-07 of the
[design bank](../interview-bank/system-design.md) through K0's structure, and adds the one thing those chapters did not
cover: sizing the runner fleet, by a simulation checked against queueing theory.

## Mental model

```text
 control plane     orchestrator (workflow engine, webhooks, job queue), templates, policy, secrets broker
 execution plane   runners: ephemeral, one job each, autoscaled per pool (by OS, size, trust level)
 speed             caches keyed on the right inputs (lock files, Dockerfile order), remote build cache,
                   dependency proxy, parallel shards, test selection
 artefacts         built once, stored by digest, signed, promoted between environments (E6)
 delivery          GitOps reconciles environments; progressive rollout; rollback by redeploying a digest
 capacity          offered load (erlangs) = jobs a minute x minutes per job; queueing explodes near 100%
 cost              runner-hours; idle pools cost, cold starts cost time
```

## How it actually works

### The lab

`labs/21-system-design/run-k3.sh` runs `k3sim.py`, a seeded discrete-event simulation of a runner fleet over a
working day. It first checks the simulator against the Erlang C formula, the standard result for a queue served by
several identical servers, and then compares fleet policies over 20 simulated days each. Everything is **simulated
or computed from stated assumptions**. Nothing is measured on a real CI system. The assumptions:

- 12,000 jobs a day (1,000 engineers, 4 pipelines each, 3 jobs per pipeline);
- an hourly working-day profile peaking at 20.2 jobs a minute;
- job times exponentially distributed with a mean of 8 minutes;
- one FIFO queue;
- for autoscaling, a 2-minute start for a new runner.

Autoscaling follows the rule GitHub documents for Actions Runner Controller: the target is `minRunners` plus the jobs
assigned, capped by `maxRunners` ([E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md#autoscaled-runners-on-kubernetes-actions-runner-controller-from-documentation)).
The simulation is seeded, so runs 2 and 3 printed identical output (3 checks passed in each).

### Clarify (minutes 0-5)

- **Repositories and languages**: a monorepo or many repos? Build tools? This changes caching and test selection.
- **Targets**: containers on Kubernetes, VMs, mobile, serverless?
- **Today's pain**: queue time, build time, flaky tests, outages of the CI system, cost, security findings?
- **Trust**: do forks or external contributors trigger builds? Which builds may touch production credentials?
- **Compliance**: separation of duties, audit, signed artefacts?

Restated scope for SD-07: about 1,000 engineers in several hundred repositories, mostly containers deployed to
Kubernetes, GitHub-style workflows, self-hosted runners for cost and network access, and a goal of feedback on a pull
request in under 10 minutes.

### Numbers (minutes 5-10, computed)

```text
jobs a day            1,000 x 4 pipelines x 3 jobs = 12,000
peak                  20.2 jobs a minute (the working-day profile's busiest hours)
offered load          peak: 20.2 x 8 min = 161.8 erlangs (runners busy at once, on average); daily average 66.7
Erlang C sizing       P(wait > 1 min) <= 5% at the peak: 175 runners; at the daily average: 77
storage (example)     artefacts and caches: jobs a day x size x retention; e.g. 12,000 x 200 MB x 7 days = 16.8 TB
(computed: k3sim.py size, estimate.py storage; the job counts and sizes are interview assumptions)
```

An erlang is the average number of runners busy at once: arrival rate times job length. That one number sizes the
fleet. The gap between peak and average, 162 against 67 erlangs, is the whole cost question.

### Interface (minutes 10-15)

For engineers, the interface is a pipeline definition: reusable templates they call with a few parameters, not
hand-written shell. For the platform: runner pools selected by label (size, OS, trust level), a secrets broker issuing
short-lived credentials through OIDC instead of stored keys
([E6](../05-iac-cicd-gitops/06-cicd-architecture.md#secrets-and-oidc-in-ci-from-documentation)), an artefact store
addressed by digest, and a deploy API, which is a commit to the GitOps repository
([E8](../05-iac-cicd-gitops/08-gitops-argocd-flux.md)).

### High-level design (minutes 15-27)

```text
 git host --webhook--> orchestrator (queue, templates, policy)
                          |  assigns jobs by pool label
              +-----------+------------+---------------+
              v            v            v               v
        pool: standard  pool: large   pool: untrusted  pool: deploy (prod creds via OIDC, protected
        ephemeral pods  ephemeral    (forks; own nodes, branches only)
        (ARC-style)     VMs          sandboxed)
              |
        remote build cache, dependency proxy, registry (digests, signatures, SBOMs)
              |
        GitOps repo --> reconcilers per cluster --> progressive rollout (canary, automatic rollback)
```

Choices and their reasons:

- **Ephemeral runners, one job each.** On a persistent runner in E7's lab, a background process left by one job read
  the next deploy job's token from its environment and command line; a new container per job stopped it
  ([E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md#persistent-versus-ephemeral-runners-measured-containers)).
- **Pools by trust.** Forks and external contributors get their own pool on their own nodes, with no secrets. Only the
  deploy pool can get production credentials, and only from protected branches.
- **Speed from remote caches.** Ephemeral runners start cold, so cache keys must name every input (E7 measured a key
  that omitted one), and build layers must be ordered so dependencies cache
  ([E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md#cutting-a-40-minute-build-a-method)).
- **Build once, promote by digest** ([E6](../05-iac-cicd-gitops/06-cicd-architecture.md#build-once-promote-by-digest-measured)),
  signed with provenance ([F8](../06-devsecops-supply-chain/08-signed-image-admission.md)).
- **Delivery through GitOps** with canaries and automatic rollback
  ([E10](../05-iac-cicd-gitops/10-trunk-based-release-safety.md#rollouts-that-go-wrong-rollback-and-roll-forward-measured-kind)).

### Deep dive 1: sizing the runner fleet (simulated)

The simulator first reproduces Erlang C on a stationary case (10 runners, 8 erlangs, 300,000 jobs). It gave a
probability of waiting of 0.404 against Erlang C's 0.409, and a mean wait of 1.58 against 1.64 minutes, within 5%.
Then the working day, 20 days per policy:

```text
policy                                  p50 wait   p95 wait (median / worst day)   jobs that waited   runner-hours a day
static 77 (sized for the average)       255 min    508 / 541 min                   95%                2,195
static 175 (Erlang C for the peak)      0          0.52 / 2.66 min                 14%                4,248
static 190 (85% busy at peak)           0          0 / 0 min (worst-day p99 1.18)  1%                 4,612
autoscale from zero, 2-min start        2.0 min    2.0 / 2.0 min                   100%               1,998
autoscale, warm pool 50 in 08-18        0          2.0 / 2.0 min                   16% (6.8% in hours) 2,140
autoscale, warm pool 50 all day         0          0.02 / 0.12 min                 6%                 2,815
job time actually used: about 1,600 hours a day
(simulated, run-k3.sh runs 2 and 3, identical; 20 seeded days per policy)
```

What this shows:

- **Sizing for the average fails completely.** At peak, 77 runners face 162 erlangs, so the queue grows all morning and
  the median job waited over four hours.
- **The Erlang-sized pool is fragile.** At 92% busy, it met its target on a typical day, but on the worst of 20 days the
  p95 wait was 2.7 minutes. An hour with a few percent more jobs than average built a backlog that took the next hour
  to drain. Fifteen more runners (85% busy at peak) kept p95 at zero every day. This is A18's rule: latency rises
  steeply near full utilisation ([A18](../01-foundations/18-numbers.md#utilisation-and-latency)).
- **Static pools pay for the night.** 4,600 runner-hours to run 1,600 hours of jobs is about 34% busy.
- **Autoscaling from zero halves the cost and charges every job the start time.** That is 2 minutes in this model, on
  top of the cold caches E7 measured.
- **A warm pool in working hours costs little.** It started 93% of working-hour jobs at once for 7% more runner-hours
  than scaling from zero. GitHub's ARC documentation notes it has no scheduled minimums and suggests a cron job to
  change `minRunners` on a schedule. Off-hours jobs still pay the start time.

For SD-07: ephemeral autoscaled pools with a scheduled warm pool sized near the arrival rate times the start time
(20 a minute x 2 minutes = 40, so 50). That costs about half the runner-hours of a static fleet that never queues. Keep
a cap (`maxRunners`) as a cost and blast-radius limit, and alert on queue time per pool.

### Deep dive 2: trust in the pipeline (earlier measurements)

The CI system holds the keys to production, so it is a target:

- **Script injection**: untrusted text (a pull request title) interpolated into a shell step ran as code in E6's
  lab. Pass such values through environment variables
  ([E6](../05-iac-cicd-gitops/06-cicd-architecture.md#script-injection-through-an-expression-measured-act)).
- **Third-party actions**: a moved tag silently changes what runs; pin by commit SHA
  ([E6](../05-iac-cicd-gitops/06-cicd-architecture.md#a-moved-tag-versus-a-sha-pin-measured-plain-git)).
- **Credentials**: OIDC federation for short-lived cloud credentials, scoped to repository, branch and environment;
  no long-lived keys in CI secrets.
- **Isolation**: ephemeral runners, separate pools and nodes for untrusted code, no Docker socket in shared runners.
- **Provenance**: signed artefacts with build provenance, verified at admission, so only CI-built images run
  ([F8](../06-devsecops-supply-chain/08-signed-image-admission.md)).

### Deep dive 3: the platform as a product (documentation, practice)

Measure the platform the way its users feel it. Queue time and run time per pipeline, split, because E7's method
starts there. Flaky-test rate. And DORA's delivery metrics. The current DORA guide lists five: change lead time,
deployment frequency, failed deployment recovery time, change fail rate and deployment rework rate. DORA reports that
throughput and stability go together for most teams rather than trading off. E10 shows how these metrics are gamed
([E10](../05-iac-cicd-gitops/10-trunk-based-release-safety.md#dora-metrics-and-how-they-are-gamed-definitions-from-documentation-computed-on-a-synthetic-history)).
Templates are versioned, rolled out like software, and owned. Exceptions have a path.

### Failure analysis (minutes 37-42)

```text
 runner capacity     queue time rises at peak -> autoscaling cap and warm pool; alert on queue time per pool
 orchestrator down   nobody can merge or deploy -> SaaS status or HA orchestrator; documented break-glass deploy
 cache poisoned      a bad cache entry reaches many builds -> content-addressed keys, scoped by branch, rebuild path
 compromised build   attacker code with CI credentials -> ephemeral runners, pool isolation, short-lived OIDC,
                     signed provenance checked at admission
 bad template change every pipeline breaks at once -> versioned templates, staged rollout of template updates
 registry outage     builds cannot push, deploys cannot pull -> pull-through caches near clusters, retries
 cloud quota         autoscaler cannot add runners at peak -> quotas raised ahead, maxRunners within them (D10)
 limits of the host  GitHub documents per-repository trigger and queue limits and a 24-hour self-hosted queue limit
```

### Operations (minutes 42-45)

SLOs for the platform: queue time p95 per pool, pipeline success rate excluding test failures, and orchestrator
availability. Cost per pipeline and per team, from runner-hours. Capacity reviews against hiring plans. An on-call
rotation for CI with runbooks for the table above.

## Hands-on

```bash
bash labs/21-system-design/run-k3.sh                                   # about 15 seconds; Python 3 only
python3 labs/21-system-design/k3sim.py size 161.8 8 1 0.05             # runners for P(wait > 1 min) <= 5%
python3 labs/21-system-design/k3sim.py day autoscale 30 2 1000 scheduled
```

Break-it exercises (predict first):

1. Change the start time to 5 minutes. How big must the warm pool be, and what happens to its cost?
2. Size a static pool at 80% busy at peak. How does its worst day compare with 190 runners?
3. Set `maxRunners` to 150 in the autoscaled policy. What happens at 10:00?
4. Double the jobs a day (a monorepo that runs every test on every change). Which policy degrades least?
5. Replace the exponential job times with fixed 8-minute jobs in `k3sim.py`. Does queueing get better or worse, and
   why?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Builds slow only at 10:00-16:00 | Pool near or over its capacity at peak | Queue time per hour, runners busy | Size for the peak with margin; autoscale |
| Every job takes 2+ minutes longer since moving to autoscaling | Cold start and cold caches | Queue time equals start time | Warm pool in working hours; remote caches |
| Occasional bad hours despite "enough" runners | Pool sized at 90%+ busy; ordinary surges build a backlog | Queue spikes after busier hours | Lower target utilisation |
| Cost doubled with no more builds | Static pool sized for peak, idle at night | Runner busy share | Autoscale; scheduled minimums |
| A cached step produced a stale artefact | Cache key omitted an input | Key versus real inputs (E7) | Key on every input; scope caches |
| A pull request exfiltrated a secret | Untrusted input interpolated into a script, or fork builds with secrets | Workflow logs (E6) | Environment variables, separate pools, no secrets for forks |
| All pipelines failed after a platform change | Shared template changed everywhere | Template version history | Versioned templates, staged rollout |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Hosted runners (SaaS) | No fleet to run | Per-minute cost; network access to private resources; limits |
| Self-hosted static pool | Warm caches, predictable | Pays for idle; persistent runners leak between jobs |
| Self-hosted ephemeral, from zero | Cheapest, isolated | Start time on every job; cold caches |
| Ephemeral with scheduled warm pool | Most jobs start at once, small extra cost | Schedules to maintain; off-hours still cold |
| One shared pool | Better queueing (A18: larger pools queue less) | Noisy builds; one trust level |
| Pools per trust level and size | Isolation, right-sized machines | Fragmented capacity queues more |

Default for SD-07: self-hosted ephemeral runners in a few pools by trust and size, scheduled warm pools in working
hours, remote caches, OIDC credentials, signed artefacts promoted by digest, GitOps delivery. It flips to hosted
runners for a small organisation without private network needs, and to static pools where start times or licences
dominate.

## Production concerns

- **Queue time is the first SLI**: users feel waiting before they feel run time.
- **Caches**: keys on every input, scoped so untrusted branches cannot poison trusted builds.
- **Quotas**: runner autoscaling depends on cloud quotas and node capacity at the same peak.
- **Security**: OIDC everywhere, SHA-pinned third-party actions, no Docker socket on shared runners, separate untrusted
  pool.
- **Cost reports per team** from runner-hours, with idle time visible.
- **Change management** for the platform itself: versioned templates and staged rollouts.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Size runners for the average." | In the simulation, the average-sized pool kept jobs waiting a median of four hours. |
| "Erlang C gives the pool size, done." | At 92% busy the computed size missed its target on the worst of 20 days; leave margin. |
| "Autoscaling is free speed." | From zero, every job waited the 2-minute start in the model, plus cold caches. |
| "Warm pools are expensive." | A working-hours pool of 50 added 7% runner-hours and started 93% of working-hour jobs at once. |
| "Persistent runners are fine with cleanup steps." | In E7, deleting the workspace did not stop a leftover process taking the next job's token. |
| "CI is a developer tool, not production." | It holds production credentials; treat it as production. |

## Interview section

### Say it out loud (about 60 seconds)

> 1,000 engineers at about 12,000 jobs a day peak near 20 jobs a minute. At 8 minutes each, that is about 160 runners
> busy at once, against 67 on the daily average. In a simulation checked against Erlang C, a pool sized for the
> average queued for hours. The Erlang-sized pool of 175 missed its target on bad days at 92% busy, and 190 never
> queued but ran 34% busy. Ephemeral autoscaled runners cost half as much but make every job wait the start time. A
> warm pool in working hours started 93% of those jobs at once for 7% more runner-hours. So: ephemeral runners in pools
> by trust and size, scheduled warm pools, remote caches with complete keys, OIDC credentials, signed artefacts
> promoted by digest, GitOps delivery with canaries. The SLI I watch first is queue time.

### Fundamental

**Q1. How many runners do 1,000 engineers need?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Turning usage into offered load.

**Strong answer.** Jobs a day times minutes per job, shaped by the working day. With 12,000 jobs, 8 minutes each and
a peak of about 20 a minute, that is about 160 runners busy at once at peak and 67 on average. A pool sized for the
average queues all day at peak. Erlang C says 175 for at most 5% of jobs waiting over a minute. A simulation showed
that size was fragile on bad days, and about 190, 85% busy at peak, never queued. Autoscaling changes the question
from size to start time and warm pools.

**Follow-ups.** *Where do the inputs come from?* The CI system's own history: jobs per hour and durations. *What if
jobs are not exponential?* Less variable job times queue less; the simulator can take a measured distribution.

</details>

**Q2. Persistent or ephemeral runners?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Isolation against speed.

**Strong answer.** Ephemeral, one job each, for isolation. In E7's lab, a process left behind by one job on a
persistent runner took the next deploy job's token; with a new container per job it could not. The cost is a cold start and cold caches on every job.
Remote caches and a warm pool cover most of that.

**Follow-ups.** *Untrusted forks?* Their own pool, own nodes, no secrets.

</details>

### Senior

**Q3. Moving to autoscaled runners made every build two minutes slower. What do you do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Start time and warm pools.

**Strong answer.** Scaling from zero means each job waits for a runner to start. In the simulation, every job waited
the full 2 minutes. ARC's `minRunners` keeps idle runners ready. Its target is `minRunners` plus the jobs assigned.
Size the warm pool near arrival rate times start time: at 20 jobs a minute and 2 minutes, about 40, so 50. Schedule it
for working hours, since ARC has no schedule and its docs suggest a cron job. In the model that started 93% of
working-hour jobs at once for 7% more runner-hours. Also cut the start itself: smaller runner images, pre-pulled
images, remote caches.

**Follow-ups.** *Off-hours?* They still pay the start; usually acceptable.

</details>

**Q4. How do you stop a pull request from stealing production credentials?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** CI threat model.

**Strong answer.** Never interpolate untrusted text into scripts; E6 measured a pull-request title executing. Pass it
through environment variables. Forks run in a separate pool without secrets. Production credentials come only through
OIDC, scoped to protected branches and environments, short-lived. Third-party actions are pinned by SHA. Runners are
ephemeral. Artefacts are signed with provenance and verified at admission, so a stolen build path cannot deploy an
unsigned image.

**Follow-ups.** *Reviewing workflow changes?* Code owners on workflow files.

</details>

### Staff

**Q5. CI costs too much and engineers complain it is slow. Both at once. Where do you start?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Separating capacity from efficiency, with data.

**Strong answer.** Split each pipeline's time into queue time and run time, per hour of the day. Slow and expensive
together usually means a static fleet sized for the peak and idle at night, plus long runs from cold caches or
repeated work. Then fix each part. For capacity: ephemeral autoscaling with a scheduled warm pool. In the simulation
that is about half the runner-hours of a static fleet that never queues, with 93% of working-hour jobs starting at
once. For run time: cache keys on every input, layer order, test selection and sharding. Report cost per team and
queue time as SLOs, and review them monthly.

**Follow-ups.** *What would you not do?* Shrink the static fleet to the average: the simulation queued for hours.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Load | erlangs = jobs a minute x minutes per job; SD-07: 162 at peak, 67 average |
| Erlang C | P(wait > 1 min) <= 5%: 175 runners; fragile at 92% busy (worst-day p95 2.7 min); 190 never queued |
| Average-sized | 77 runners: median wait 255 min (simulated) |
| Autoscale | ARC target = minRunners + assigned jobs (cap maxRunners); from zero every job waits the start |
| Warm pool | about rate x start time; scheduled 08-18: 93% of working-hour jobs at once, +7% runner-hours |
| Trust | ephemeral runners, pools by trust, OIDC, SHA-pinned actions, no untrusted interpolation, signed digests |
| DORA (five) | lead time, deploy frequency, failed deployment recovery time, change fail rate, rework rate |

## Self-check

1. Why did a pool sized by Erlang C for the peak still have bad days?
2. What does a warm pool buy, and how would you size it?
3. Why is a pool sized for the daily average so much worse than "a bit slow"?
4. Which three controls stop a malicious pull request from deploying?
5. What is the first SLI for a CI platform, and why?

<details markdown="1"><summary>Answers</summary>

1. It ran 92% busy at peak; an hour with a few percent more jobs than average pushed it over capacity and the
   backlog took long to drain. The steady-state formula averages over such hours.
2. Runners already started, so jobs skip the start time; size it near arrival rate times start time and schedule it
   for working hours.
3. At peak the arrival rate exceeds its capacity (162 against 77 erlangs), so the queue grows for as long as the peak
   lasts: hours, not minutes.
4. No secrets for fork builds, untrusted text kept out of scripts, OIDC credentials limited to protected branches,
   plus signed artefacts verified at admission.
5. Queue time per pool: it measures capacity directly and is what engineers notice first.

</details>

## Sources

- Erlang (unit), Wikipedia: Erlang C formula and its assumptions (Poisson arrivals, exponential holding times,
  M/M/c). <https://en.wikipedia.org/wiki/Erlang_(unit)>
- GitHub Docs: deploying runner scale sets with Actions Runner Controller (`minRunners`, `maxRunners`, no scheduled
  minimums); Actions limits (self-hosted queue time 24 hours, workflow trigger and queue limits, runners per group).
  <https://docs.github.com/en/actions/tutorials/use-actions-runner-controller/deploy-runner-scale-sets>,
  <https://docs.github.com/en/actions/reference/limits>
- DORA: software delivery performance metrics (five metrics, throughput and instability).
  <https://dora.dev/guides/dora-metrics-four-keys/>
- Handbook: [E6](../05-iac-cicd-gitops/06-cicd-architecture.md), [E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md),
  [E8](../05-iac-cicd-gitops/08-gitops-argocd-flux.md), [E10](../05-iac-cicd-gitops/10-trunk-based-release-safety.md),
  [F8](../06-devsecops-supply-chain/08-signed-image-admission.md), [A18](../01-foundations/18-numbers.md).
- Lab: `labs/21-system-design/run-k3.sh` and `k3sim.py`; runs 2 and 3.
