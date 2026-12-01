# K0 System design: method and scoring rubric

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [A18](../01-foundations/18-numbers.md) (capacity maths, queueing, availability arithmetic);
[G1](../07-observability-sre/01-slis-slos-error-budgets.md) (SLOs); [D10](../04-cloud/10-resilience.md) (failure
domains, static stability). The rest of Part K uses this chapter's structure for every design.

**Progress**

- [ ] I can run a 45-minute design from a one-line prompt without running out of time before the deep dives
- [ ] I can say what interviewers score, and what separates a senior answer from a staff answer
- [ ] I can turn requirements into numbers, and numbers into a design decision
- [ ] I can do a failure analysis by failure domain, not by component
- [ ] I ran the estimation lab and timed myself on at least two prompts from the bank

## Why this exists

A system design interview gives you a one-line prompt and about 45 minutes. Most candidates who fail know enough.
They fail on structure (practice). They draw boxes before they know what the system must do. They spend twenty minutes
on a database schema nobody asked about. They list four options without choosing one. Or they run out of time before
the part that shows seniority: failures, operations and trade-offs. Infrastructure roles (SRE, platform, DevOps,
cloud) add their own weighting. Expect more on failure domains, capacity, rollout, observability and cost, and less on
product features (practice). This chapter gives a repeatable structure, the scoring themes that public sources
describe, and an estimation method checked against published arithmetic. Every design in Part K uses it.

## Mental model

```text
 0-5    clarify       who uses it, what it must do (top 3), what it must NOT do; one-line restatement
 5-10   numbers       scale, read/write mix, latency and availability targets as SLOs, data size, growth;
                      only the numbers that will change a decision
 10-15  interface     API or system boundary, core entities, data flow
 15-27  high level    the simplest design that meets the functional requirements, then scale it
 27-37  deep dives    the crux: the 1-2 hardest parts, chosen by you, each with a decision and its reason
 37-42  failures      by failure domain: process, node, zone, Region, dependency, bad deploy, overload
 42-45  operations    rollout, observability (SLIs), capacity, cost; what you would build next
 throughout           say assumptions aloud, decide, give the trade-off, check the clock
 (the timings are the handbook's suggestion, practice; Hello Interview publishes similar durations)
```

Google's SRE workbook frames the same work as a loop of four questions: is it possible, can we do better, is it
feasible, and is it resilient. You go round the loop more than once, at growing scale. The 45-minute plan above is
one pass through that loop, with time kept back for the questions that resilience and operations raise.

## How it actually works

### The lab

`labs/21-system-design/run-k0.sh` checks `estimate.py` against arithmetic that others have published: the NALSD
chapter of Google's SRE workbook, [A18](../01-foundations/18-numbers.md)'s worked example and
[D10](../04-cloud/10-resilience.md)'s zone sizing. Everything is computed, nothing is measured. The helper exists so
later Part K chapters can show their capacity maths reproducibly. In the interview itself you do this arithmetic by
hand. It passed 3 of 3 checks.

### What the interviewer scores (documentation, secondary sources, practice)

No large company publishes its full system design rubric. What is public points the same way:

- **Amazon** (SDE II interview prep page): expect at least one design question. The interviewer will ask about your
  design, and you should ask questions to complete and validate it. The page lists the objectives as practicality,
  accuracy, efficiency, reliability, optimization and scalability.
- **Google's SRE workbook** (chapter 12, NALSD): the ability to go from a whiteboard sketch to concrete resource
  estimates is described as a skill Google expects of its SREs. The chapter says sound reasoning and assumptions
  matter more than any final number.
- **Hello Interview** (a preparation site run by former interviewers; a secondary source) names four themes common to
  rubrics: problem navigation, solution design, technical excellence, and communication and collaboration. Its most
  common failures: too little requirements gathering, time spent on trivial parts, getting stuck, and not delivering a
  working system.

The rubric below combines these with the handbook's own emphasis for infrastructure roles. It is a **synthesis**
(practice), not any company's rubric. Use it to score yourself:

| Dimension | Weak | Senior | Staff |
|---|---|---|---|
| Problem navigation | Starts drawing at once; misses a key constraint | Clarifies, sets the top 3 requirements and SLOs, keeps to time | Finds the crux in minutes; says what not to build; reframes the problem if it is the wrong one |
| Numbers | None, or many that change nothing | Estimates that size the design, with assumptions said aloud | Uses numbers to reject designs ("one node holds this, so no sharding") |
| Design | Boxes without data flow; buzzwords | A working design that meets the requirements, scaled step by step | The simplest design that works; every component justified; extension points named |
| Depth | Cannot go below the box | Goes deep on one or two components when asked | Chooses the deep dives; draws on real systems they have run |
| Failure and operations | "Add redundancy" | Failure by domain, SLOs, rollout, monitoring | Blast radius, cells, recovery without the control plane, cost and the operating team |
| Trade-offs | Lists options without choosing | Chooses, with a reason | Chooses, says what would change the choice and how to test it |
| Communication | Monologue or silence; defensive | Structured, checks in, uses the board well | Talks like a peer, short on basics, adjusts to the interviewer's probes |

### Senior and staff (secondary sources, practice)

Hello Interview's guidance on levels says all candidates must deliver a complete design. Mid-level candidates cover
the basics. Senior candidates get through the basics quickly and spend the time on deep dives, which they lead
themselves rather than wait for the interviewer to point at problems. Its staff-level article describes a different
interview, not a more polished senior one. Its five points, paraphrased:

1. **Match the interviewer's level.** Do not explain textbook basics unless asked.
2. **Find the crux.** Wave through the routine parts, name the hard parts early, and spend the time there.
3. **Cut complexity.** Ask whether scale is really needed before building for it. A single node or in-memory data is
   easier to run than a distributed system.
4. **Show depth from experience.** Bring in systems you have actually built or run.
5. **Decide.** Choose and justify; do not hand the interviewer a menu of options.

Infrastructure interviews add one thing (practice): the staff answer usually talks about the **operating** of the
system, not only its building. Who is on call, how it is rolled out, how a bad change is contained, what it costs,
and what happens when the control plane is down ([D10](../04-cloud/10-resilience.md)).

### The NALSD loop: from possible to resilient (documentation)

Google's SRE workbook calls its iterative style Non-Abstract Large System Design. It has two phases:

- **Basic design.** *Is it possible?* Design as if RAM, CPU and bandwidth were unlimited. *Can we do better?* Make it
  faster, smaller or simpler.
- **Scale it up.** *Is it feasible* within money and hardware? *Is it resilient*: what happens when a component, or a
  whole datacenter, fails? *Can we do better?*

The chapter's worked example (an ads click-through dashboard) shows the loop. It starts on one machine and computes
the log volume: 500,000 queries a second at 2 KB each is 86.4 TB a day. It then shows that one machine fails on IOPS
(2,500 disks at 200 IOPS each) and on RAM (1,563 machines of 64 GB for 100 TB), and that one machine is a single point
of failure anyway. It moves to a distributed join, then sharding with replicas, then several datacenters with
consensus. Each step is a design that worked at the previous scale and failed at the next. The lab reproduces those
three figures. The conclusion's four questions are a usable checklist for any design: possible without magic, as
simple as reasonable, within practical constraints, and able to survive inevitable disruptions.

### Numbers: when and how (documentation, computed)

Sources disagree here. NALSD treats turning a design into resource estimates as the core skill. Hello Interview
advises against computing users, QPS and storage up front when the result changes nothing, and suggests estimating
during the design when a decision depends on it. Both can be right. The rule that reconciles them (practice): **do a
calculation when its answer can change the design**. Examples: whether the data fits on one node or in memory,
whether one database can take the write rate, whether a link or NAT gateway is the bottleneck, how much spare
capacity a zone loss needs.

Method, from NALSD and A18:

1. **State assumptions aloud**, and round them up (NALSD rounds each log entry up to 2 KB).
2. **Use scientific notation** to avoid unit mistakes: 5 x 10^5 per second x 8.64 x 10^4 seconds a day
   x 2 x 10^3 bytes = 8.64 x 10^13 bytes, which is 86.4 TB.
3. **Convert daily to per second**: a day is 86,400 s, so a million a day is about 12 a second. Peaks are several
   times the average ([A18](../01-foundations/18-numbers.md#numbers-to-carry-in-your-head)).
4. **Check each resource** that could bind: CPU, memory, disk IOPS, network, connections (Little's law), and
   quotas ([D10](../04-cloud/10-resilience.md#quotas-documentation-computed)).
5. **Add the failure margin**: N/(N-1) for N zones ([D10](../04-cloud/10-resilience.md#sizing-for-an-az-loss-computed)),
   and a target utilisation well below 100% ([A18](../01-foundations/18-numbers.md#utilisation-and-latency)).

```text
                                                    helper     published
NALSD: query log a day (5e5/s x 2 KB)               86.4 TB    86.4 TB/day
NALSD: disks at 200 IOPS for 5e5 writes/s           2,500      2,500
NALSD: 64 GB machines for 100 TB in RAM             1,563      1,563
A18: 10M users x 20 requests a day, average/peak    2,315/s, 6,944/s    about 2,300, about 7,000
A18: 7,000/s x 50 ms CPU, 8 cores, 60%              350 cores, 73 servers    350, about 73
A18: the same, to lose one of three zones           111 (37 per zone)    about 110
A18: in flight at 0.1 s (Little's law)              700        700
D10: load of 4 instances, 3 AZs                     6          6
(computed, labs/21-system-design/run-k0.sh, 3 of 3 checks passed)
```

The one difference is rounding. A18 multiplies the total by 1.5 and gets about 110. Rounding per zone gives 37 in each
of three zones, so 111. Both are fine in an interview if you say which you did.

### Failure analysis by domain (practice)

"Add redundancy" scores little. A failure analysis walks outward through failure domains and, for each, says what
breaks, what users see, and what limits the damage:

```text
 process / pod      restarts; in-flight requests fail -> retries with backoff, idempotency (G14)
 node               rescheduling; capacity drops -> headroom, PodDisruptionBudgets
 zone               a third of capacity gone -> run at (N-1)/N, zonal resources duplicated (D10)
 Region             DR strategy and its RPO/RTO; data replication mode decides loss (D10, G15)
 dependency         slow is worse than down -> timeouts, circuit breakers, load shedding (G14)
 bad change         the most common cause of incidents (practice) -> canaries, staged rollout, cells (E10, D10)
 overload           retry storms, queues -> admission control, shedding, backpressure (G14)
 control plane      cannot launch, scale or edit DNS during the event -> static stability (D10)
```

Name the SLO each failure would breach, and how you would detect it ([G1](../07-observability-sre/01-slis-slos-error-budgets.md),
[G2](../07-observability-sre/02-burn-rate-alerting.md)). That links the design to how it is run.

### Infrastructure prompts differ (practice)

Product-style prompts ("design a URL shortener") centre on the data model and the read path. Infrastructure prompts
("design a multi-tenant Kubernetes platform", "design a CI system for 1,000 engineers") centre on:

- **Tenancy and isolation**: noisy neighbours, quotas, blast radius, security boundaries.
- **Control loops**: what is desired state, who reconciles it, and what happens when the reconciler is down.
- **Change**: how the platform itself is upgraded and rolled out without breaking every tenant.
- **Observability and SLOs** for the platform as a product, measured from its users' side.
- **Cost**: who pays, how it is attributed, where it grows faster than use.
- **The humans**: on-call load, self-service against tickets, paved roads.

The Part K chapters each take one such prompt through the full structure.

## Hands-on

```bash
bash labs/21-system-design/run-k0.sh       # seconds; bash and Python 3; no Docker
python3 labs/21-system-design/estimate.py servers 7000 0.05 8 0.6 3
```

Practice drill (no lab):

1. Pick a prompt from the [system design bank](../interview-bank/system-design.md). Set a 45-minute timer.
2. Talk aloud, recording yourself, and draw on paper or a whiteboard tool.
3. Score the recording against the rubric above, one row at a time. Note the minute you reached the deep dives and the
   failure analysis.
4. Redo the same prompt a week later. The second attempt should reach the deep dives by minute 27.

Break-it exercises (predict first):

1. Use binary units (1 TB = 2^40 bytes) in the NALSD volume. How far does 86.4 move, and does it change any decision?
2. Rerun the A18 sizing for four zones. How many servers, and why fewer than for three?
3. Compute NALSD's machines at 256 GB of RAM each. At what size would the design stop needing sharding at all?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Out of time with no failure analysis | Too long on requirements or the schema | Minute you reached deep dives | Timebox; announce the plan at minute 0 |
| Interviewer keeps asking "why?" | Components without reasons | Unjustified boxes | One reason per component, tied to a requirement |
| Interviewer says "let's assume it's bigger" | Design does not scale, or no numbers | No estimates | Estimate when it decides something; scale step by step |
| Design rejected as overbuilt | Complexity added for scale that is not needed | Sharding a dataset that fits on one node | Ask the size first; start simple (NALSD's "can we do better") |
| "Which would you choose?" | Options listed, none chosen | Menus of 2-4 options | Decide, give the reason and what would change it |
| Low marks despite a correct design | Memorised answer to a different question | Requirements ignored | Restate requirements; design for this prompt |
| Generic failure section | No failure domains | "Add redundancy" | Walk the domains; name the SLO each breaches |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Estimate up front | Grounds the design early (NALSD) | Time spent on numbers that may change nothing |
| Estimate when needed | Time for design and deep dives | Risk of a design that fails a size check late |
| Breadth first | A complete working design early | Less time for depth |
| Depth on the crux | Shows seniority | Needs a complete skeleton first |
| Strict timeboxes | Reach failures and operations | Can feel abrupt; adjust to the interviewer's lead |
| Simple design first | Easy to reason about and extend | Must show how it scales when pushed |

A defensible default: a complete simple design by minute 27, numbers only where they decide something, then deep dives
you choose. Follow the interviewer whenever they steer.

## Production concerns

The same structure works outside interviews: design documents and design reviews ask the same questions.

- **Write the requirements and SLOs first** in a design doc, and the non-goals.
- **Keep the estimates in the document**, with their assumptions, so they can be checked later against real load
  ([G12](../07-observability-sre/12-capacity-load-testing.md)).
- **Review by failure domain** and by change: how is it rolled out, and how is a bad change contained?
- **Revisit** when a number changes by an order of magnitude: NALSD's lesson is that each design holds at one scale.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "There is one correct design." | Interviewers score reasoning and trade-offs; NALSD says reasoning matters more than final values. |
| "Always start with capacity estimates." | Sources disagree; calculate when the answer can change the design. |
| "More components show more knowledge." | Unneeded complexity scores against you, most of all at staff level. |
| "Listing trade-offs is enough." | Choose, and say what would change the choice. |
| "The interviewer is just watching." | It is collaborative; questions and probes are signals to follow. |
| "Failure analysis means adding replicas." | It means walking failure domains, users' impact, detection and recovery. |

## Interview section

### Say it out loud (about 60 seconds)

> I start by restating the problem and agreeing the top three requirements, what is out of scope, and targets as SLOs.
> Then only the numbers that can change the design: data size, request rate, read/write mix. Then the interface and a
> simple design that works, which I scale step by step. Google's NALSD loop is a good checklist: is it possible, can
> it be better, is it feasible, is it resilient. Around minute 27 I pick the one or two hardest parts and go deep,
> making a decision with a reason each time. Then I walk failure domains (process, node, zone, Region, dependency,
> bad change, overload) and say what users see and which SLO breaks. I finish with rollout, observability and cost.
> Interviewers score navigation, design, depth, and communication more than any final number.

### Fundamental

**Q1. How do you structure a 45-minute system design interview?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** A plan, and the discipline to keep time.

**Strong answer.** About five minutes to clarify: users, the top three requirements, what is out of scope. Five for
numbers that matter and SLOs. Five for the interface and entities. Ten to twelve for a simple high-level design,
scaled step by step. Ten for deep dives on the hardest parts, which I choose. Five for failure analysis by domain, and
the last few minutes for rollout, observability and cost. I say the plan at the start and check the clock. If the
interviewer steers, I follow.

**Follow-ups.** *What if they want to skip ahead?* Go there; come back to the skeleton if time allows. *How do you use
the whiteboard?* Requirements and numbers on one side, the design in the middle, open questions listed.

</details>

**Q2. When do you do capacity estimates?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Numbers as decision tools, not ritual.

**Strong answer.** When the answer can change the design. Does the dataset fit on one node or in memory? Can one
database take the write rate? How many machines, and how much spare for a zone loss? I state assumptions, round up,
use powers of ten, and check each resource that could bind: CPU, memory, IOPS, network and connections. Google's NALSD
example shows the value: 500,000 queries a second at 2 KB is 86.4 TB a day, which rules out a single machine on both
IOPS and RAM. Estimates nobody uses waste time.

**Follow-ups.** *Average or peak?* Peak, often several times the average. *Units?* Say decimal or binary; it rarely
changes a decision.

</details>

### Senior

**Q3. Halfway through, the interviewer says "now assume ten times the traffic". What do you do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Scaling a design step by step.

**Strong answer.** Recompute the numbers that bind and find what breaks first. Usually that is the write path of the
stateful part, the hottest key, a connection limit or a single queue. Stateless tiers scale out behind a load
balancer. For the state: caching for reads, then partitioning by a key that spreads load, replicas for reads,
asynchronous processing for work that can wait. I say what each step costs, for example consistency, operational load
or cross-partition queries. This is NALSD's second phase: is it still feasible, and still resilient?

**Follow-ups.** *Hot keys?* Split or replicate the key, cache it, or rate-limit the tenant. *When to shard?* Only when
one node cannot take the data or the write rate.

</details>

**Q4. What separates a staff answer from a senior one?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Self-awareness about level.

**Strong answer.** Both deliver a full design. A senior candidate leads deep dives and goes deep where asked. A staff
candidate finds the crux early and spends the time there, cuts complexity, and decides rather than listing options.
They do not explain textbook basics unless asked, and they bring in real systems they have run. In infrastructure
roles they also cover how the system is operated: blast radius, rollout, recovery without the control plane, cost and
the team that runs it.

**Follow-ups.** *How do you show depth without a lecture?* One concrete example with a number, then move on.

</details>

### Staff

**Q5. "Design a metrics platform for the company." Talk me through your first eight minutes.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Navigating an ambiguous infrastructure prompt.

**Strong answer.** Restate it and ask who the users are (service teams, on-call, capacity planners) and what they do:
alerting, dashboards, long-term trends. Agree the top requirements: ingest from all services, alert within a minute,
query recent data fast, keep a year at lower resolution. Agree the non-goals: logs and traces are separate. Then the
numbers that decide the design, because cardinality, not request rate, dominates a metrics system. How many services
and instances, series per instance, scrape interval, retention? From active series and samples a second I can tell
whether one Prometheus per cluster with federation or remote write is enough, or a horizontally scaled store is
needed ([G3](../07-observability-sre/03-prometheus-internals.md)). Then the SLOs for the platform itself: ingestion
lag, query latency, alert delivery. And the crux I would earmark: cardinality control per tenant.

**Follow-ups.** *Why not estimate request rate?* Series and churn decide memory and cost, so estimate those. *What is
the blast radius of one bad tenant?* Per-tenant limits and isolation.

</details>

## One-screen cheat sheet

| | |
|---|---|
| 45 minutes | clarify 5 · numbers 5 · interface 5 · high level 12 · deep dives 10 · failures 5 · operations 3 |
| NALSD | possible? better? feasible? resilient? Iterate at growing scale |
| Scored | navigation, design, depth, communication (Hello Interview); practicality, accuracy, efficiency, reliability, optimization, scalability (Amazon) |
| Numbers | only when they change a decision; assumptions aloud; powers of ten; peak not average |
| Conversions | 86,400 s a day; 1M a day is about 12/s; 1 KB x 1B = 1 TB |
| Sizing | cores = rate x CPU s; / target utilisation; x N/(N-1) for zones; Little: in flight = rate x latency |
| Failure domains | process, node, zone, Region, dependency, bad change, overload, control plane |
| Staff | crux early, cut complexity, decide, depth from experience, operating the system |

## Self-check

1. You are at minute 30 and have not started the failure analysis. What do you do?
2. Why does NALSD start with a single machine it knows will not work?
3. When is computing storage per day a waste of interview time?
4. What does "decide, don't list" mean in practice?
5. Give the failure domains you would walk for a stateless API in front of a database in one Region.

<details markdown="1"><summary>Answers</summary>

1. Say so, wrap the current deep dive in one sentence, and walk the failure domains briefly; a design with no
   failure analysis scores worse than a shallower deep dive.
2. To find out which constraint breaks first (IOPS, RAM, single point of failure). That shows what the distributed
   design must solve.
3. When the answer cannot change the design, for example when the store is clearly distributed anyway, or the data
   obviously fits on one node.
4. Choose one option, give the reason tied to a requirement, and say what would make you change it.
5. Process or pod, node, zone (capacity left, zonal NAT, the database's standby), Region (DR strategy), the database as
   a dependency (slow or failing over), a bad deploy, overload and retries, and the control plane during recovery.

</details>

## Sources

- Google SRE Workbook, chapter 12: Introducing Non-Abstract Large System Design (the iterative loop, the worked
  example's figures, the four questions). <https://sre.google/workbook/non-abstract-design/>
- Amazon Jobs: SDE II interview prep (system design question, interviewer questions, objectives).
  <https://www.amazon.jobs/content/en/how-we-hire/sde-ii-interview-prep>
- Hello Interview, System Design in a Hurry: introduction (rubric themes, levels) and delivery framework (stages and
  durations, estimation only when needed); "5 Keys to Staff-Level System Design Interviews". Secondary sources written
  by former interviewers. <https://www.hellointerview.com/learn/system-design/in-a-hurry/introduction>,
  <https://www.hellointerview.com/learn/system-design/in-a-hurry/delivery>,
  <https://www.hellointerview.com/blog/staff-level-system-design>
- System Design Primer: how to approach a design question (use cases and constraints, high-level design, core
  components, scaling). <https://github.com/donnemartin/system-design-primer>
- Tech Interview Handbook: system design interview guide (types of design interviews, who is asked them).
  <https://www.techinterviewhandbook.org/system-design/>
- Handbook chapters: [A18](../01-foundations/18-numbers.md) (estimation, queueing, availability),
  [D10](../04-cloud/10-resilience.md) (failure domains, static stability, quotas),
  [G14](../07-observability-sre/14-reliability-patterns.md) (overload, retries, shedding).
- Lab: `labs/21-system-design/run-k0.sh` and `estimate.py`.
