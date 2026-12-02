# E9 Progressive delivery

**Reading time:** 25 minutes · **Priority:** P1 · **Last verified:** 2026-12-03
**Prerequisites:** [E10](10-trunk-based-release-safety.md) (a bad version a Deployment completes in under 2 seconds,
feature flags, measured), [E8](08-gitops-argocd-flux.md) (GitOps), [E11](11-database-migrations.md) (schema changes),
[G1](../07-observability-sre/01-slis-slos-error-budgets.md) (SLIs).

**Progress**

- [ ] I can write a canary with an analysis that gates promotion, and say what it costs users when the version is bad
- [ ] I can compare canary, blue/green and feature flags on exposure, speed and cost
- [ ] I can choose the metric, threshold and duration of an analysis, and avoid analysing noise
- [ ] I can say how to progressively deliver a stateful or schema change

## Why this exists

E10 measured the problem: a Kubernetes Deployment rolled out a version that passed its readiness probe but returned
errors in under two seconds, to every pod. Progressive delivery puts a measurement between "deployed" and "everyone
gets it". Interviews ask: *what metric gates a canary and for how long? canary, blue/green or flags? how do you canary
a schema change?* This chapter measures canary and blue/green with Argo Rollouts v1.10.2 on kind, with an analysis
that sends real requests to the new version. Lab: `labs/13-gitops-argocd/run-e9.sh`, 2026-12-03, runs 2 and 3
(run 1 read the users' results before the load had finished; an exploratory run exposed a measurement race, below).

## Mental model

```text
 canary       new ReplicaSet gets a share (by replicas, or exactly with a traffic router) -> analysis -> more -> all
              exposure: share x error rate x time until the analysis decides
 blue/green   new ReplicaSet runs beside the old behind a preview Service -> analysis -> switch the active Service
              exposure: none before the switch; the switch is all-at-once
 analysis     a metric measured against the NEW version (provider: Prometheus, Datadog, web, Job...) with a
              threshold, a count, an interval and a failure limit; Failed -> abort -> back to stable
 flags        deploy the code dark, release it by turning a flag on for a percentage (E10); no new pods
```

## How it actually works

### The setup (measured)

A Rollout `web` (5 replicas) of a small Python server whose version and error rate come from the environment, with
`canaryService` and `stableService`, and these steps: `setWeight: 20`, an analysis, `setWeight: 60`, `pause: 10s`.
The AnalysisTemplate's only metric is a Kubernetes **Job** (`e9/check.py`) that sends 200 requests to the canary
Service and exits non-zero above a 2% error rate; Argo Rollouts' docs say a Job metric is successful if the Job
completes with exit code 0 and failed otherwise. A Fortio pod sends users' traffic, 20 requests a second, through the
main Service, which selects both versions. Without a traffic router, the docs say the canary weight is a best effort by
replica count: 20% of 5 replicas is one pod.

### Canary: good and bad versions (measured, runs 2 and 3)

| Change | Result | Time to decision | Users' errors through the main Service |
|---|---|---|---|
| v2, error rate 0 | Analysis Successful (0 of 200 failed); promoted through 60% to 100%; `Healthy` | 33 s | 0 of 1,200 |
| v3, error rate 30% | Analysis **Failed** (61 and 62 of 200, 31%); **aborted**: canary scaled to 0, stable (v2) kept at 5, `Degraded`, message `Step-based analysis phase error/failed: Metric "error-rate" assessed Failed due to failed (1) > failureLimit (0)` | 20 to 21 s | **20 and 31 of 800 (2.5% and 3.9%)** |

A canary does not protect users from a bad version; it **limits** how many see it and for how long. Here one pod in
five served the bad version until the analysis decided: roughly a fifth of requests times a 30% error rate for about
20 seconds. The levers are the first step's weight (smaller with a traffic router than with replica counting), the
analysis duration, and its sensitivity. After the abort the Rollout stays `Degraded` with the old version serving;
it does not retry on its own.

### A measurement race, and its price (measured)

In an exploratory run without a delay on the metric, a blue/green pre-promotion analysis failed a **good** version:
6 of 200 requests (3%) were connection errors, because the analysis Job started while the preview Service's endpoints
were still changing. The lab's template now has `initialDelay: 10s`. The same exploratory run, without the delay, also
showed the other side: the bad canary was aborted after 11 seconds and users saw 7 errors in 1,200 requests (0.6%),
against 20 to 31 in 800 with the delay. **Every second of delay or analysis is a second of exposure to a bad
version**, and every analysis that measures a target in transition produces false failures. Wait for readiness,
not for a guess, where the analysis provider allows it, and keep the first canary step small.

### Blue/green: the same versions (measured, runs 2 and 3)

Rollout `bg` (3 replicas) with `activeService`, `previewService` and a pre-promotion analysis against the preview
Service, automatic promotion on success:

| Change | Result | Time | Users' errors through the active Service |
|---|---|---|---|
| v3, error rate 30% | Pre-promotion analysis **Failed** (60 to 66 of 200); never promoted; active Service still answered `version v1` | 20 to 21 s | **0 of 800** |
| v2, error rate 0 | Analysis Successful; active switched to the new ReplicaSet | 20 s | 0 of 900 |

Blue/green kept users entirely away from the bad version, at the cost of running a full second copy (3 extra pods
here) during the analysis, and of an all-at-once switch: whatever the analysis did not catch (load-dependent bugs,
real user behaviour) reaches everyone at once. Argo Rollouts' docs describe a post-promotion analysis and a
`scaleDownDelaySeconds` (30 s by default) that keeps the old ReplicaSet for a fast switch back.

### Choosing the gate (practice)

- **Metric**: the service's SLIs on the **new** version: error ratio and latency percentile from your metrics system
  (Prometheus provider), compared with the stable version or with an absolute threshold. The lab's Job is a synthetic
  check, which works without metrics infrastructure but only sees the requests it sends.
- **Duration and volume**: enough requests to tell 1% from 0.1% (the lab's 200 requests distinguish 31% from 2%, not
  0.5% from 0.2%). Low-traffic services need longer analyses or synthetic load.
- **Failure policy**: `failureLimit`, `consecutiveErrorLimit` and inconclusive results; an analysis that cannot measure
  should not promote.
- **Abort means rollback, not repair**: the next step is a revert in Git (GitOps) so that desired state matches what
  runs.

### Stateful and schema changes (practice, with E11)

Canaries switch code, not data. A schema change must be compatible with both versions while both run: expand first
(add nullable columns, new tables), deploy and canary the code that writes both, migrate data, then contract in a
later release (E11 measured the locking side). Feature flags decouple the release of the new behaviour from the
deploy, so a data-path change can be ramped per tenant and turned off without a redeploy. Stateful sets with
partitioned rollouts (`partition`) give a canary per ordinal for the software, not for the data.

## Hands-on

```bash
bash labs/13-gitops-argocd/run-e9.sh   # about 6 minutes; Docker, kind, kubectl; KEEP=1 keeps cluster e9
```

Exercises:

1. Set the first step to `setWeight: 10` with 10 replicas and repeat B. How many users see errors now?
2. Make v3's error rate 1%. Does the analysis catch it with 200 requests? With 2,000?
3. Add a background analysis (`strategy.canary.analysis`) that runs through all steps, and compare abort times.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Good versions fail analysis at random | Analysis measures a target in transition; too few samples | `initialDelay` or readiness wait; more samples; compare with stable |
| Bad version promoted | Metric does not see the failure (only health checks, wrong labels) | Measure the new version's SLIs; test the gate with a bad build |
| Canary takes hours | Low traffic, long pauses | Synthetic load, fewer steps, flags for exposure control |
| Users still hit errors with a canary | Exposure = weight x error rate x time | Smaller first step, traffic router, faster analysis |
| Blue/green bad switch | Analysis before promotion missed a load bug | Post-promotion analysis, quick switch back while the old RS exists |
| Rollout `Degraded` forever | Aborted; nothing reverts desired state | Revert in Git; alert on Degraded |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Canary | Real traffic on the new version, limited blast radius | Some users see a bad version; needs good metrics |
| Blue/green | No user sees an unpromoted version; instant switch back | Double capacity during release; all-at-once exposure |
| Feature flags | Release without deploy; per-user targeting; instant off | Flag debt; code paths to test both ways |
| Plain rolling Deployment | Simple | No gate: E10 rolled out a bad version in under 2 s |

## Production and senior notes

- **Test the gate**: ship a deliberately bad build to staging and check that the analysis fails it.
- **Compare against stable**, not only absolute thresholds, so that background noise does not fail every release.
- **Wire aborts into GitOps**: Argo CD shows a Degraded Rollout; the revert belongs in Git.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "A canary protects users from bad releases." | It limits exposure: 2.5 to 3.9% of users' requests failed before the abort (measured). |
| "Waiting longer before analysing is free." | The 10 s delay that stopped false failures roughly tripled users' errors (measured). |
| "Blue/green is a safer canary." | No exposure before the switch, but the switch is all-at-once and needs double capacity (measured). |
| "setWeight 20 sends 20% of traffic." | Without a traffic router it is a replica ratio (docs); 1 of 5 pods here. |

## Interview section

### Say it out loud (about 60 seconds)

> Progressive delivery puts a measurement between deploy and full release. With Argo Rollouts, a canary step sets a
> weight, then an analysis measures the new version's error rate or latency and promotes or aborts. In a lab a bad
> version was aborted in about 20 seconds, but 2.5 to 4% of users' requests had already failed, because one pod in
> five served it during the analysis: exposure is weight times error rate times time. Blue/green with a pre-promotion
> analysis kept users at zero errors but ran a second full copy and switches everyone at once. I gate on SLIs of the
> new version compared with stable, test the gate with a bad build, watch for analyses that measure a target in
> transition, and use expand-and-contract plus flags for schema changes.

### Fundamental

**Q1. Canary versus blue/green?** Canary shifts a share of real traffic step by step with analysis between steps;
blue/green runs a full new copy, analyses it, then switches all traffic.

### Senior

**Q2. What metric gates a canary, and for how long?** The service's SLIs on the canary (error ratio, latency
percentile), ideally relative to stable, over enough requests to detect the difference you care about; with a
failure limit and an inconclusive policy.

**Q3. How do you canary a schema change?** You do not canary the schema; you make it compatible with both versions
(expand), canary the code, then contract later; flags ramp the behaviour.

### Staff

**Q4. Design release safety for 200 services.** Default Rollout template with canary steps and an SLI analysis from
the shared metrics system, compared with stable; gates tested continuously with bad builds; flags for risky
behaviour; aborts alert and revert in Git; blue/green only where double capacity is affordable and canary exposure is
not.

## One-screen cheat sheet

| | |
|---|---|
| Canary | steps: setWeight -> analysis -> ...; weight = replica ratio without a traffic router |
| Blue/green | preview Service + pre-promotion analysis -> switch active; old RS kept 30 s |
| Analysis | metric on the new version; Job metric: exit 0 = success; failureLimit; initialDelay |
| Lab (Argo Rollouts 1.10.2) | bad canary aborted in 20 s, users 2.5 to 3.9% errors; blue/green 0%; good canary 33 s |
| Exposure | weight x error rate x time to decision |
| Schema | expand, canary code, contract later; flags for behaviour |

## Self-check

1. Why did users see errors even though the canary was aborted?
2. Why did a good version once fail its analysis?

<details markdown="1"><summary>Answers</summary>

1. One pod in five served the bad version for the ~20 s the analysis needed.
2. The analysis started while the preview Service's endpoints were changing and counted connection errors; a 10 s
   initial delay fixed it, at the cost of longer exposure for bad canaries.

</details>

## Sources

- Argo Rollouts docs (v1.10): Canary (setWeight without traffic routing is a replica-ratio best effort)
  <https://argo-rollouts.readthedocs.io/en/stable/features/canary/>; BlueGreen (prePromotionAnalysis,
  scaleDownDelaySeconds) <https://argo-rollouts.readthedocs.io/en/stable/features/bluegreen/>; Analysis (abort on
  failure, failureLimit) <https://argo-rollouts.readthedocs.io/en/stable/features/analysis/>; Job metrics
  <https://argo-rollouts.readthedocs.io/en/stable/analysis/job/>
- Handbook lab: `labs/13-gitops-argocd/run-e9.sh` (Argo Rollouts v1.10.2, kind with Kubernetes 1.37.0; 2026-12-03).
