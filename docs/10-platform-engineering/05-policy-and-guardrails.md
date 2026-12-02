# J5 Policy and guardrails

**Reading time:** 20 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [J2](02-idp-backstage-golden-paths.md) (the golden path lab);
[F2](../06-devsecops-supply-chain/02-policy-as-code-iac.md), [F3](../06-devsecops-supply-chain/03-kyverno-admission.md),
[F4](../06-devsecops-supply-chain/04-kyverno-gatekeeper-vap.md) (the policy engines, measured).

**Progress**

- [ ] I can explain the difference between a gate and a guardrail, and why the paved road matters more
- [ ] I can place each check where its feedback is fastest and its enforcement is hardest to bypass
- [ ] I can roll a policy out without blocking delivery
- [ ] I can run exceptions as a process with owners and expiry

## Why this exists

Every platform has rules: no public buckets, no privileged containers, signed images only, budgets. The
interview question is *how do you enforce them without blocking delivery?* Part F measured the engines;
this chapter is about the operating model that makes them acceptable to the teams they constrain. Most
evidence is from earlier labs, cited where it was measured; one measurement is new (how long each check takes
to give feedback).

## Mental model

```text
 gate       a stop at the end: "submit, wait, get rejected" (approval boards, late scans)
 guardrail  automatic, always on, explains itself, has an exception path; you rarely hit it on the paved road
 paved road defaults that already satisfy the guardrails (J2), so most teams never see a denial
 placement  editor/pre-commit -> pull request -> admission -> runtime -> account and cloud guardrails
            earlier = faster feedback; later = harder to bypass; important rules run in both places
 rollout    observe (audit) -> warn -> enforce, with reports and owners for every violation
 exception  narrow, owned, justified, expiring, reviewed, visible
```

## How it actually works

### Paved road first, guardrails second (measured in J2)

J2's golden-path output passed every guardrail (Checkov on Kubernetes, Dockerfile and Actions; F8's Kyverno
policies; the Backstage catalogue rules; the skip-reason lint) with no work from the team. A copy edited the way
services drift failed five of seven, and one risky edit (an action pinned by tag) failed none. Two consequences:
when guardrails and the paved road agree, enforcement is invisible to most teams; and guardrails alone always
have gaps, so the defaults carry more of the safety than the checks do.

### Where each check runs (measured, across labs)

| Stage | Check | Feedback time (measured) | Can a team bypass it? |
|---|---|---|---|
| Pull request | Checkov on the J2 service (3 frameworks) | 15 to 21 s per run, three runs (mostly start-up) | Yes, if the check is optional or skipped |
| Pull request | Kyverno CLI with F8's policies | about 3 s | Same |
| Pull request | Skip-reason lint (F2) | about 0.25 s | Same |
| Admission | Kyverno webhook | about 1 ms per call (F4) | Not by the team; but webhooks admitted bad pods while the engine was down (F3, F4) |
| Admission | ValidatingAdmissionPolicy | about 0.01 to 0.03 ms per check (F4) | No; kept enforcing with the engine down (F3, F4) |
| Runtime | Falco alert | same second (F10) | Detection only; Tetragon can enforce |

The pattern: put each important rule in two places, the pull request (fast, explanatory, where the developer
is) and admission or the account (cannot be skipped). Static scans also miss values only known at plan time
(F2), so infrastructure rules belong on the plan JSON in the apply job as well.

### Rolling a policy out without blocking delivery (measured in F3)

F3 measured why "just switch it on" breaks things: after a policy moved to Deny, an existing non-compliant
Deployment could not be updated, could not scale up, and lost its only pod for good after a deletion, because
the replacement pod was denied. The rollout that avoids this:

1. **Observe**: the policy in Audit; PolicyReports (or audit annotations) list every violator.
2. **Fix forward on the paved road**: update the template (J2) so new services comply.
3. **Warn**: developers see the message on every apply; nothing is blocked.
4. **Burn down**: violators fixed or given time-boxed exceptions; reports tracked as a metric.
5. **Enforce**: new namespaces first, then all; keep the rule in CI too.

### Exceptions as a process (measured in F3, practice)

F3 measured the mechanics of Kyverno's `PolicyException`: an exception in a namespace not allowed for
exceptions was stored with only a warning and ignored; `expiresAt` in the past stopped it applying. The
process around it:

| Element | Why |
|---|---|
| Request with a reason and an owner | Makes the risk a decision someone owns |
| Narrow match (one workload, one policy) | Limits what the exception exempts |
| Expiry date, enforced (`expiresAt`) | Exceptions that never expire become the policy |
| Review by the policy owner, not the requester | Separation of duties |
| Exceptions stored in one place with restricted write access | Whoever can write one can switch a policy off |
| Visible counts per team and policy | Many exceptions mean the rule or the paved road is wrong |

The same applies to suppressions in static scanners: F2 measured that Checkov accepts a skip with no reason, so
CI must require one.

### Signals that a guardrail is wrong (practice)

A guardrail is product (J1). Its users tell you when it is wrong: high exception counts, repeated skips of
the same rule, "temporary" workarounds, tickets that ask how to get around it. The fix is usually one of: make
the paved road satisfy it by default, narrow the rule to the real risk, or add the missing knob to the platform
API (J3).

## Hands-on

```bash
bash labs/23-platform/run-j2.sh                 # paved road against drift
bash labs/06-supply-chain/run-f3.sh             # Audit, Warn, Deny and exceptions on Kyverno
```

Exercise: pick one rule (for example "every container sets requests"). Write where it runs (PR, admission,
runtime), its rollout steps with dates, the exception process, and the metric that tells you it is working.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Teams call the platform "the blocker" | Rules enforced before the paved road satisfies them | Update templates first; warn before deny |
| Rules bypassed quietly | Only checked in an optional CI step | Enforce at admission or in the account as well |
| Old workloads break after enforcement | Deny with violators still running (F3) | Observe and burn down first |
| Exceptions pile up forever | No expiry, no owner | `expiresAt`, reviews, counts on a dashboard |
| A guardrail misses a real risk | Rule coverage gap (J2: tag-pinned action) | Add the check; keep safe defaults meanwhile |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Checks in CI only | Fast feedback | Bypassable |
| Admission only | Cannot be skipped | Late, terse feedback; engine availability (F3, F4) |
| Both | Fast and enforced | Two places to keep in sync (test both from one source) |
| Manual approval gates | Judgement | Slow; does not scale; people stop reading |

## Production and senior notes

- **One source of truth for each rule**, tested with good and bad fixtures, and run in CI and admission.
- **Every denial message says how to fix it**, ideally with a link to the paved road.
- **Measure guardrails like a product**: denials, exceptions, time to fix, and teams affected.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "More checks means safer." | The paved road carried safety the checks missed (J2, measured). |
| "Enforcing in CI is enough." | It can be skipped; admission cannot by the team. |
| "Exceptions undermine policy." | Unmanaged ones do; owned, expiring exceptions make strict rules tolerable. |

## Interview section

### Say it out loud (about 60 seconds)

> Guardrails, not gates: automatic checks that explain themselves, on top of a paved road that already passes
> them, so most teams never hit a denial. In a lab, a golden-path service passed every check while a drifted
> copy failed five of seven, and one risky edit slipped past all of them, so defaults carry real weight. I run
> important rules twice: in the pull request, where Checkov took about 15 to 20 seconds and the Kyverno CLI
> about 3, and at admission, where they cannot be skipped. Rollout is audit, warn, burn down, enforce, because
> switching straight to deny froze existing workloads; exceptions are narrow, owned and expiring.

### Fundamental

**Q1. Gate or guardrail?** A gate is a stop at the end that teams wait on; a guardrail is automatic, always on,
explains itself and has an exception path.

### Senior

**Q2. How do you enforce without blocking delivery?** Paved road that complies by default, checks early and at
admission, audit then warn then enforce, owned and expiring exceptions, and denial messages that say how to fix.

### Staff

**Q3. A security rule has 200 exceptions. What do you do?** Treat it as product feedback: find the common cause,
fix the paved road or narrow the rule or add a platform knob, set expiry on the rest, and report the burn-down.

## One-screen cheat sheet

| | |
|---|---|
| Placement | PR (fast, explains) + admission/account (cannot skip) + runtime (detect) |
| Feedback (measured) | Checkov 15-21 s, Kyverno CLI ~3 s, lint 0.25 s, webhook ~1 ms, VAP ~0.01 ms |
| Rollout | audit → warn → burn down → enforce |
| Exceptions | narrow, owned, reasoned, `expiresAt`, reviewed, counted |
| Wrong rule signals | many exceptions, repeated skips, workarounds |

## Self-check

1. Why run a rule both in CI and at admission?
2. What did F3 show happens if you skip the burn-down step?

<details markdown="1"><summary>Answers</summary>

1. CI gives fast, explanatory feedback but can be skipped; admission cannot be skipped by the team but gives
   late, terse feedback.
2. Existing violators could no longer be updated or scaled, and a deleted pod was never replaced.

</details>

## Sources

- Handbook labs and chapters: [J2](02-idp-backstage-golden-paths.md), [F2](../06-devsecops-supply-chain/02-policy-as-code-iac.md),
  [F3](../06-devsecops-supply-chain/03-kyverno-admission.md), [F4](../06-devsecops-supply-chain/04-kyverno-gatekeeper-vap.md),
  [F10](../06-devsecops-supply-chain/10-runtime-security.md).
- CNCF platforms white paper (secure by default, self-service). <https://tag-app-delivery.cncf.io/whitepapers/platforms/>
- Feedback timings: measured on 2026-12-02 on the J2 lab output (`labs/23-platform/out/cart`), three runs each, with
  Checkov 3.4.5 and Kyverno CLI 1.20.0 on the authoring machine.
