# J8 Build vs buy

**Reading time:** 20 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [J1](01-platform-as-a-product.md) (what belongs in the platform),
[J7](07-cost-showback-chargeback.md) (cost thinking).

**Progress**

- [ ] I can list the costs of building, buying and self-hosting, including the ones people forget
- [ ] I can run a total-cost-of-ownership comparison and find the input that flips it
- [ ] I can say when to build, and when not to, beyond cost
- [ ] I can plan how to leave a vendor before signing with it

## Why this exists

Every platform capability (CI, observability, a developer portal, secrets, feature flags) poses the same
question: build it, buy it, or run an open-source project yourself? Interviews ask *when do you build?* and
*how do you exit a vendor?* This chapter gives a framework and a small model. Every number in the model is an
**assumption**, labelled as such; the value is in the structure and in finding which assumption decides the
answer. Lab: `labs/23-platform/j8/tco.py` (computed).

## Mental model

```text
 TCO       = people (build, integrate, operate, upgrade, support) + licences + infrastructure + exit
 build     when it is your differentiation, nothing fits, or scale makes everything else more expensive
 buy       when it is undifferentiated, a vendor does it well, and you can leave
 self-host when open source fits and you can staff its operation
 always    the decision is sensitive to a few inputs: find them, check them, revisit them
```

## How it actually works

### The costs people forget (practice)

| Option | Obvious cost | Forgotten costs |
|---|---|---|
| Build | The first version | Maintenance forever, on-call, security fixes, documentation, the opportunity cost of the team |
| Buy | Licence | Integration, identity and access setup, data export, price increases at renewal, exit |
| Self-host open source | "Free" | Operations, upgrades, scaling, the expertise to debug it, contributing fixes upstream |

People time usually dominates, which is why the loaded cost per engineer is one of the most sensitive inputs.

### A worked model (computed, assumptions)

The example is a developer portal for 400 engineers over three years. Assumptions, all invented: $200,000
loaded cost per engineer-year; build needs 3 engineers in year 1 and 1.5 after; SaaS costs $360 per developer per
year plus 0.5 engineer to integrate and 0.25 to run, and leaving costs 1 engineer-year; self-hosting needs 1.5
engineers to set up, 1 to run, and $24,000 a year of infrastructure.

| Option | Year 1 | Year 2 | Year 3 | Three-year total |
|---|---|---|---|---|
| Build | $600,000 | $300,000 | $300,000 | $1,200,000 |
| Buy | $244,000 | $194,000 | $194,000 | **$632,000** |
| Buy, and leave at the end of year 3 | $244,000 | $194,000 | $394,000 | $832,000 |
| Self-host open source | $324,000 | $224,000 | $224,000 | $772,000 |

Buy wins under these assumptions, unless you expect to leave: including the exit, self-hosting is cheaper.

### Which assumption decides (computed)

Moving one input at a time, with the others at baseline, the cheapest option changed:

| Input | Baseline | Cheapest option changes when |
|---|---|---|
| Engineers using it | 400 | 550 or more: self-host (licences grow per seat, operations do not) |
| SaaS price per developer per year | $360 | $480 or more: self-host |
| Loaded cost per engineer-year | $200,000 | at $80,000 (lowest scanned): self-host |
| Engineers to run the self-hosted version | 1.0 | lower than baseline (0.25): self-host |
| Engineers to maintain a build | 1.5 | never, between 0.25 and 4: build did not win anywhere in the scan |

The useful output is this table, not the totals. It says what to verify before deciding (seat growth, the
renewal price, how much operation the open-source option really needs) and what to watch afterwards. Build lost
everywhere because the example capability is undifferentiated; for a capability that is your product's edge,
the comparison is not about cost.

### When to build (practice)

Build when the capability is **differentiating** (it makes your product better than competitors'), when
**nothing fits** your constraints (data residency, scale, integration with internal systems), or when **scale**
makes per-seat or per-usage pricing more expensive than a team. Do not build to avoid a procurement process, to
keep engineers interested, or because the first version looks small; the maintenance column is the expensive one.

### Exit before entry (practice)

Plan how to leave before signing:

- **Data**: can you export all of it, in an open format, without the vendor's help?
- **Interfaces**: are you coupled to open standards (OpenTelemetry, OCI, SQL, OIDC) or to proprietary APIs?
- **Contract**: renewal price caps, notice periods, data return and deletion clauses.
- **Abstraction**: a thin internal layer (your platform API, J3) so swapping the backend does not touch every
  team.
- **Exercise**: estimate the exit cost (the lab's 1 engineer-year) and include it in the comparison.

## Hands-on

```bash
python labs/23-platform/j8/tco.py
```

Exercises:

1. Replace the assumptions with a real capability in your organisation. Which input decides?
2. Add a price increase of 15% a year at renewal for the SaaS option. Does the decision change?
3. Add a "time to value" column: months until teams can use each option, and its cost in delayed work.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Built tool nobody can maintain | Maintenance not in the plan | Count maintenance FTE in the TCO; ownership |
| Vendor price doubles at renewal | No exit plan, no price cap | Exit before entry; contract terms; abstraction layer |
| "Free" open source eats a team | Operations not costed | Self-host cost includes people and expertise |
| Decision never revisited | One-time spreadsheet | Revisit when the sensitive inputs change |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Build | Fit, control, possible differentiation | Highest long-term people cost |
| Buy | Speed, someone else operates it | Lock-in, price risk, less control |
| Self-host open source | Control, no licence | Operations and expertise |
| Managed open source (a vendor runs the project) | Open interfaces, less operation | Licence-like cost, some lock-in |

## Production and senior notes

- **Write the decision record**: options, assumptions, sensitivity, the exit plan, and the date to revisit.
- **Prefer open interfaces** whatever you choose; they lower every future switch.
- **Count the platform team's attention** as the scarcest input.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Open source is free." | Self-hosting cost $772,000 over three years in the model, mostly people. |
| "Building is cheaper long term." | Not for undifferentiated capabilities; maintenance dominated (computed). |
| "Buy is the safe choice." | Only with an exit plan; the exit cost changed the answer (computed). |

## Interview section

### Say it out loud (about 60 seconds)

> I compare three-year total cost of ownership for build, buy and self-hosting open source, counting people time
> for integration, operation, upgrades and exit, not only licences. More useful than the totals is the
> sensitivity: in a worked model for a developer portal, buying won at 400 engineers, but self-hosting won at 550
> engineers, at a 33 percent higher seat price, or once the cost of leaving was counted. I build only what
> differentiates us or what nothing else fits, prefer open interfaces, plan the exit before signing, and record
> the decision with the date to revisit it.

### Fundamental

**Q1. What goes into TCO for a bought tool?** Licences, integration, identity setup, ongoing operation and support,
price increases, and the cost of leaving.

### Senior

**Q2. When do you build?** When the capability differentiates the business, nothing fits the constraints, or scale
makes buying more expensive than a team, and only with maintenance owned.

### Staff

**Q3. How do you exit a vendor?** Plan it before signing: export, open interfaces, contract terms, an internal
abstraction, an estimated exit cost in the comparison; then migrate behind the abstraction in waves.

## One-screen cheat sheet

| | |
|---|---|
| TCO | people + licences + infrastructure + exit, over 3 years |
| Model (assumptions) | buy $632k, self-host $772k, build $1.2M; buy with exit $832k |
| Sensitivity | 550 engineers or $480/seat flips to self-host; build never won |
| Build when | differentiating, nothing fits, scale |
| Exit | export, open interfaces, contract, abstraction, costed |

## Self-check

1. In the model, what made self-hosting cheaper than buying without changing any price?
2. Why is the sensitivity table more useful than the totals?

<details markdown="1"><summary>Answers</summary>

1. Counting the cost of leaving the vendor at the end of year 3, or growing to 550 engineers.
2. It shows which assumptions decide the answer, so you know what to verify and what would change the decision.

</details>

## Sources

- Handbook: [J1](01-platform-as-a-product.md) (scope and adoption), [J3](03-self-service-platform-apis.md)
  (abstractions), [J7](07-cost-showback-chargeback.md) (cost allocation).
- CNCF platforms white paper (optional and composable capabilities; teams may bring their own).
  <https://tag-app-delivery.cncf.io/whitepapers/platforms/>
- Handbook lab: `labs/23-platform/j8/tco.py` (computed; every input is an assumption; 2026-12-02).
