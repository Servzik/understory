# J1 Platform as a product

**Reading time:** 20 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** none. This is a practice chapter: it has no lab, and its claims come from the CNCF
Platforms white paper and Platform Engineering Maturity Model, cited below, and from practice, labelled.

**Progress**

- [ ] I can say what a platform is and what "platform as a product" changes about how it is run
- [ ] I can define a platform's scope and say what stays out of it
- [ ] I can name metrics that show whether the platform is working, and the ones that mislead
- [ ] I can argue mandate against attraction for adoption, and say when each is right

## Why this exists

Platform teams fail in two recognisable ways: they build a technically impressive platform nobody uses,
or they mandate a platform everybody resents and routes around. Interviews for platform and staff roles
probe exactly this: *how do you know the platform is working?* and *do you mandate it or make people
want it?* The answers come from product management, applied to internal users.

## Mental model

```text
 platform    = a curated set of capabilities (compute, data, CI/CD, observability, identity ...)
               offered through self-service interfaces (portal, API, CLI, templates) with docs
 as a product: users (developers) · problems · roadmap · adoption · feedback · deprecation
 success     = users choose it, get value fast, and stop doing undifferentiated work
 failure     = mandated, slow tickets, leaky abstractions, nobody measures anything but uptime
```

## How it actually works

### What a platform is (documentation)

The CNCF Platforms white paper describes a platform as an integrated collection of capabilities
offered to product teams through consistent, self-service interfaces, with documentation and templates.
It lists attributes a platform should have, paraphrased:

| Attribute | Meaning |
|---|---|
| Platform as a product | It exists to serve its users' requirements, designed with them |
| User experience | Consistent interfaces: portal, API, CLI, templates |
| Documentation and onboarding | Docs and examples, starter templates for new projects |
| Self-service | Users request and receive capabilities without a ticket queue |
| Reduced cognitive load | Users configure and observe services but do not operate them |
| Optional and composable | Teams can use parts of it and bring their own capabilities when needed |
| Secure by default | Security built into the offered capabilities |

The last-but-one is easy to skip and decisive: a platform that cannot be partially adopted becomes a
gate, and teams route around gates.

### What changes when you run it as a product (practice)

| Product practice | Platform equivalent |
|---|---|
| Customer research | Interview and shadow developers; read their pull requests, tickets and on-call pages |
| Problem before solution | "Getting a database takes 9 days" before "build a database operator" |
| Roadmap | Published, with what is *not* planned and why |
| Thinnest viable product | Start with documentation and one golden path; add tooling when demand is proven |
| Launch and onboarding | Migration guides, office hours, a team that pairs on the first migration |
| Feedback loops | Surveys, usage telemetry, support channel analysis |
| Deprecation | Announced timelines, migration tooling, a sunset date that is kept |

The first platform deliverable is often documentation of the paved road that already exists, not
software. The thinnest viable platform is the smallest set of capabilities that removes a real
bottleneck for a real team.

### Scope: what belongs in the platform (practice)

A capability belongs in the platform when many teams need it, it is undifferentiated (doing it
better does not make their product better), and it is risky or expensive to get wrong alone: build and
deploy pipelines, runtime clusters, databases and queues as a service, observability, secrets and
identity, policy and guardrails. It stays out when one team needs it, when it is the team's product,
or when the platform team cannot run it better than the team can. "Optional and composable" means
the boundary is a published contract, not a wall.

### How you know it is working (documentation and practice)

The white paper groups useful measures as user satisfaction and productivity, organisational
efficiency, and product and business impact. Concretely:

| Question | Measures | Trap |
|---|---|---|
| Do people choose it? | Active teams, services on the golden path, retention, churn | Counting mandated users as adoption |
| Does it make them faster? | Lead time for changes, time to first deploy for a new service, request-to-fulfilment latency for capabilities (DORA, J6) | Measuring the platform team's output instead of users' outcomes |
| Do they like it? | Satisfaction or NPS surveys, support tickets per active team | Only surveying the champions |
| Is it reliable? | SLOs for platform capabilities (G-part) | Uptime of components no user sees |
| Is it worth the money? | Cost per service or per deploy against the cost of each team doing it alone (J7, J8) | Ignoring the teams' own time as a cost |

A useful single number for a new platform is **time from "new service idea" to "running in production
with monitoring"**, measured for teams on and off the platform.

### Mandate or attract? (documentation and practice)

The CNCF maturity model describes adoption maturing from sporadic and inconsistent use, through
mandates and incentives, to the point where platform offerings draw users by their own value and users
contribute back. Practice adds the cases where a mandate is right:

| Situation | Approach |
|---|---|
| Security, compliance, cost controls (for example signed images, F8) | Mandate the *outcome* as a guardrail; make the platform the easiest way to meet it |
| Productivity capabilities (templates, preview environments) | Attract: better than the alternative, measured, optional |
| Consolidating many bespoke setups | Attract first, then deprecate the old path with dates and migration help |

A mandate without a better path produces shadow infrastructure. An attractive path without any
guardrail lets risk accumulate outside it. The usual answer is both: guardrails everyone must meet,
and a paved road that meets them by default (J5).

### Maturity, briefly (documentation)

The CNCF model describes five aspects (investment, adoption, interfaces, operations, measurement) at
four levels: provisional, operational, scalable, optimising. For example, investment moves from
voluntary or temporary effort to a dedicated team to funding based on the value delivered, which the
model says may include a chargeback system (J7). Use it to describe where an organisation is and which
aspect is holding it back, not as a target to reach on every axis.

## Hands-on

No lab. Exercise: pick a capability your organisation provides (CI, clusters, databases). Write one
page: its users and their top three problems, what is in and out of scope, the measure that would show
it working, the current adoption driver (mandate or attraction), and the next thinnest step.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Platform nobody uses | Built without users; no migration help | User research, thinnest viable product, pairing on migrations |
| Shadow infrastructure everywhere | Mandate without a better path | Make the paved road faster; guardrails on outcomes |
| Ticket queue called a platform | No self-service | API or template for the top requests |
| Platform team as a bottleneck | Everything goes through them | Self-service with guardrails; documented contracts |
| "Success" reported as uptime | No user-outcome measures | Lead time, adoption, satisfaction |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Portal first (J2) | Discoverability | Easy to build a front end for nothing |
| API and templates first | Real self-service | Less visible to leadership |
| Mandate | Fast consistency | Resentment, workarounds |
| Attraction | Durable adoption | Slower, needs measurement |

## Production and senior notes

- **Name the product manager** for the platform, even if part-time; roadmap and deprecation are their work.
- **Publish the contract**: what the platform guarantees (SLOs, support hours, upgrade policy) and what it does not.
- **Track the user's journey, not the team's tickets**: time to first deploy, time to a new database.
- **Plan the exit for every capability**: how a team leaves the paved road, and what they then own.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "A platform is a portal." | A portal is one interface; the capabilities and APIs are the platform. |
| "Mandating it proves adoption." | Mandated use measures compliance, not value. |
| "The platform must do everything." | The white paper calls for optional and composable capabilities. |

## Interview section

### Say it out loud (about 60 seconds)

> A platform is a set of shared capabilities offered through self-service interfaces with docs and
> templates, and running it as a product means treating developers as customers: research their
> problems, start with the thinnest thing that removes a real bottleneck, publish a roadmap and a
> contract, and measure outcomes: adoption and retention, time to first deploy, lead time, satisfaction,
> cost per service. For adoption I attract for productivity features and mandate only outcomes such as
> signed images, while making the paved road the easiest way to meet them, because a mandate without a
> better path creates shadow infrastructure.

### Fundamental

**Q1. What makes a platform "a product"?** Users and their problems drive it; it has a roadmap,
onboarding, feedback loops, measures of value, and a deprecation process.

### Senior

**Q2. How do you know the platform is working?** User outcomes: adoption and retention on the golden
path, time to first production deploy, lead time and change failure rate (J6), satisfaction, and cost per
service compared with the alternative.

### Staff

**Q3. Mandate or attract?** Mandate outcomes that carry risk (security, compliance, cost), and attract
for everything else by being measurably better; consolidate old paths with dates and migration help.

## One-screen cheat sheet

| | |
|---|---|
| Attributes | product, UX, docs, self-service, low cognitive load, optional and composable, secure by default |
| Start | thinnest viable platform: docs + one golden path |
| Measures | adoption and retention, time to first deploy, lead time, satisfaction, cost per service |
| Adoption | mandate outcomes, attract usage |
| Maturity | investment, adoption, interfaces, operations, measurement; provisional to optimising |

## Self-check

1. Name three platform attributes from the CNCF white paper and what breaks without each.
2. A team refuses the platform. What do you find out before escalating?

<details markdown="1"><summary>Answers</summary>

1. For example: self-service (without it, tickets and waiting), optional and composable (without it,
   the platform becomes a gate that teams route around), documentation and onboarding (without it,
   only the platform team can use the platform).
2. Their problem and their alternative: what they would lose, what is slower on the platform, what is
   missing. Often the refusal is the best product feedback you will get.

</details>

## Sources

- CNCF TAG App Delivery: Platforms white paper (definition, attributes, measures).
  <https://tag-app-delivery.cncf.io/whitepapers/platforms/>
- CNCF TAG App Delivery: Platform Engineering Maturity Model (aspects and levels, adoption drivers).
  <https://tag-app-delivery.cncf.io/whitepapers/platform-eng-maturity-model/>
- Handbook: [K1](../11-system-design/01-multi-tenant-kubernetes.md), [K3](../11-system-design/03-cicd-platform.md).
