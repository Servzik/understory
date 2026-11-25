# G11 Incident command and postmortems

**Reading time:** 45 minutes · **Priority:** P0 · **Last verified:** 2026-11-25
**Prerequisites:** [G10](10-alert-design-on-call.md) (how a page reaches a person); [G2](02-burn-rate-alerting.md)
(the burn-rate page the drill uses). Release safety and rollbacks are [E10](../05-iac-cicd-gitops/10-trunk-based-release-safety.md).

**Progress**

- [ ] I can say what the incident commander does and does not do, and name the other roles
- [ ] I can explain why mitigation comes before root cause, and why every mitigation needs verifying
- [ ] I can break an incident's duration into detection, response and mitigation, and say what shortens each
- [ ] I can write a blameless postmortem whose action items get done
- [ ] I can tell an incident story in an interview without inventing it
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

How fast someone is paged, whether anyone takes charge, whether the first action helps, and whether people outside
the response know what is going on decide much of an outage's cost; afterwards, the postmortem decides whether the
same outage happens again (practice). Interviewers ask "what does an incident commander do?", "mitigate or find
the root cause first?" and "what makes an action item real?", and almost always "tell me about an incident you
handled". Much of incident management is process, which a lab cannot measure; what it can measure is time and
impact. The lab runs a checkout service under steady load, injects three faults, pages through Prometheus and
Alertmanager, lets a scripted responder follow a runbook, and builds the timeline, the impact and a postmortem
draft from four records.

## Mental model

```text
 detect     symptom alert (SLO burn) -> page;     time: fault -> alert window fills -> group_wait -> page
 respond    acknowledge, declare an incident early, open one channel and one living incident document
 command    incident commander (coordinates, communicates, controls; decides and delegates; does not fix)
            ops / subject matter experts (the only ones changing the system)   comms (updates on a clock)
            planning or scribe (follow-ups, handoffs, the timeline)
 mitigate   stop the impact first: roll back, turn off a feature, shift traffic, add capacity;
            each step is a hypothesis: verify it against the SLI, then take the next one
 resolve    service healthy and stable; preserve the evidence (logs, change log, graphs)
 learn      blameless postmortem: impact, timeline, contributing factors, trigger; action items with
            type, priority, owner, ticket, due date; reviewed, shared, tracked to done
```

## How it actually works

### The lab

The lab script ([lab page](../labs/slo-burn-rate.md), `run-g11.sh` in `labs/14-slo-burn-rate`) runs a checkout
service (`incident/app.py`) that fails one request in three while a bad version is deployed, and one in two while
its recommendations dependency fails and the recommendations feature is on; failures are immediate (the drill
simulates errors, not slow dependencies). A client (`incident/client.py`) sends 20 requests a second against fixed
deadlines and records every result. Prometheus v3.16.0 (scrape and rules every 2 s) evaluates G2's fast-burn page
with the windows shortened for the lab (1 m and 10 s instead of 1 h and 5 min; SLO 99%, threshold 14.4 x 1% =
0.144), and Alertmanager v0.35.0 (group_wait 5 s, clustering off) sends the page to the G10 receiver.
`incident/drill.py` plays the on-call engineer: it waits for a clean start (no active page, 1 m error ratio 0),
injects the fault, waits for the page, acknowledges `ACK` seconds later, and follows a two-step runbook: roll back
a deploy from the last 30 minutes, then turn off non-critical features, verifying each step by the 10 s error
ratio (traffic flowing and the ratio below the threshold within `VERIFY` seconds). Three scenarios:

- **A:** a bad deploy.
- **B:** a harmless deploy, then 40 s later the recommendations dependency fails.
- **C:** the same fault as B, but the responder first reads the most recent error message for `READ` seconds.

`ACK`, `VERIFY` and `READ` are lab parameters (20, 20 and 10 s), not measurements. Figures are from runs 5 and 6
(6 checks, all passed in each run); runs 1 to 4 were of earlier versions, with a review after run 3 (the lab page lists what they taught).

**What is designed and what is measured.** The responder is a script, so the lab measures the mechanics of an
incident, not how people behave under pressure. Some outcomes are built in, and the text says so:

| Built into the drill | Measured |
|---|---|
| A's rollback works (the fault is the deploy) | Detection: when each window crossed the threshold, when the alert fired, when the page arrived |
| B's rollback cannot work (the deploy is harmless) | How long a working mitigation took to show in the 10 s ratio |
| C's error message names the dependency, so reading it picks the flag | Impact in two records: the client's requests and Prometheus's counter |
| The cost of B's wrong step and C's saving follow from `VERIFY`, `READ` and the error rate | That those costs match the arithmetic, so the timeline is consistent |

### Where the minutes went: detection (measured)

Scenario A's timeline from one run, built from the service's change log, the client's record, Prometheus's raw
samples (each with its own timestamp) and the receiver (UTC, offsets from the fault):

```text
11:29:53.47     +0.0 s  fault        deploy v2 (the fault)
11:29:53.56     +0.1 s  client       first failed request
11:29:54.14     +0.7 s  prometheus   first scrape that shows the new errors
11:29:58.45     +5.0 s  prometheus   10 s error ratio above 0.144 (rule evaluation)
11:30:20.45    +27.0 s  prometheus   1 m error ratio above 0.144 (rule evaluation)
11:30:20.45    +27.0 s  prometheus   CheckoutBurnRateFast firing
11:30:25.46    +32.0 s  alertmanager page received
11:30:45.61    +52.1 s  client       last failed request
11:30:45.73    +52.3 s  responder    acknowledges the page (20 s after it, a lab parameter)
11:30:45.77    +52.3 s  runbook 1    roll back v2 to v1
11:30:52.45    +59.0 s  prometheus   CheckoutBurnRateFast resolved (its endsAt)
11:30:54.00    +60.5 s  verify       error ratio below the threshold
11:30:55.48    +62.0 s  alertmanager resolved notification received
(run 5)
```

| Stage, seconds after the fault | A (1 in 3 fail) | B, C (1 in 2 fail) |
|---|---|---|
| First scrape that shows the errors | 0.1 to 0.7 | 1.1 to 1.5 |
| 10 s error ratio above the threshold | 4.6 to 5.0 | 3.5 to 3.9 |
| 1 m error ratio above the threshold, alert firing | 26.6 to 27.0 | 17.5 to 17.9 |
| Computed time for the 1 m window to cross | 25.9 | 17.3 |
| Page received | 31.6 to 32.0 | 22.5 to 23.0 |
| Firing to page (group_wait 5 s) | 5.0 | 5.0 |

Almost all of the detection time was the long window filling. With an error ratio *e* held from the fault, a
window of length *W* crosses a threshold *T* after about *W* x *T* / *e* (computed): 60 x 0.144 / 0.333 = 25.9 s for
A and 17.3 s for B and C; the measured firing times were a second or two later (a scrape and a rule evaluation),
and the page followed exactly group_wait later. So the same page fires sooner for a worse outage, and an outage
whose error ratio stays below 14.4% never triggers this page at all; it is left to the slower burn-rate alerts (G2's
6-hour pair also pages; the 3-day pair opens a ticket). With the production windows of 1 hour and 5 minutes the
same arithmetic gives minutes. The response side is set by people: here a fixed `ACK` of 20 s; in a real rotation
the paging tool's time to acknowledge (G10). The resolved notification came up to one group_interval (10 s) after
the alert's end time, on Alertmanager's tick.

### Mitigate first, and verify (measured, with the costs computed)

| Scenario | Steps taken | Page to mitigation | Failed requests (of all sent, fault to end) | Share of a 30-day 99% budget |
|---|---|---|---|---|
| A: a bad deploy | rollback (verified) | 20.3 s | 346 to 348 of 1373 to 1382 | 0.067% |
| B: unrelated deploy, then a failing dependency | rollback (no effect), then feature off (verified) | 40.5 to 40.7 s | 635 of 1606 to 1607 | 0.122% |
| C: as B, error read first (READ 10 s) | feature off (verified) | 30.2 to 30.4 s | 526 to 531 of 1398 to 1399 | 0.101 to 0.102% |

In scenario A the runbook's first step was right by design, and the rollback stopped the failures at once (the
last failed request was the one sent just before it). The measured part is the verification: the 10 s ratio
confirmed the fix 8.2 s after the rollback, the time the short window needed to fall below the threshold.
In scenario B the most recent change was the harmless deploy, and the same runbook rolled it back. The ratio did
not move within `VERIFY` (20 s), so the responder took the next step, and turning the feature off worked. The wrong
step cost 203 to 204 failed requests: exactly the time it took times the error rate (computed: 204), so
the cost scales with the verification window and the outage's severity. In scenario C the responder spent `READ`
(10 s) reading the most recent error message, which named the dependency by design, and went straight to the
flag; page to mitigation was 30.2 to 30.5 s against 40.6 to 40.7 s in B, a difference of `VERIFY` minus `READ`, as the
arithmetic says.

What follows from that arithmetic (computed and practice):

- **Mitigate before you root-cause.** Rolling back, turning off a feature, draining a zone or adding capacity
  restores service without understanding the bug. The Google SRE workbook states the aim as first stopping the
  impact and then finding the root cause, and the SRE book's priorities are to stop the bleeding, restore service
  and preserve the evidence (documentation). In scenario B nobody needed to know why the dependency failed to stop
  the errors.
- **A mitigation is a hypothesis.** "We rolled back" is not "we are fixed". PagerDuty's incident commander guide
  makes verification an explicit step, with a backup plan if the action did not work (documentation). Know how long
  your SLI takes to show a working fix (here 8.2 s), wait about that long plus a margin, and move on.
- **Reading the evidence pays only if it is faster than being wrong.** A wrong first step costs the verification
  window at the outage's error rate; reading costs the reading time at the same rate. Reading first wins when it
  takes less time than the chance of a wrong first step times the verification window (computed): at the drill's
  10 failures a second, a 60-second read would have cost about 600 failed requests, three times what B's wrong
  rollback cost. In a real incident with more than one person, do both at once: the commander gives the cheap,
  reversible step to one person and the errors and change log to another (practice).
- **Preserve the evidence.** The lab kept the change log, the error messages with counts and times, the client's
  record and Prometheus's series; the postmortem's facts came from them.

### Impact from the records (measured)

In every scenario the client's count of failed requests and the difference of Prometheus's failure counter between
the fault and the end agreed exactly (A: 346 to 348 and 346 to 348). That is expected here: both count the same
requests over a local network with no timeouts, so it shows the records are consistent, not that they always
agree. In production the counts differ through load-balancer errors, retries, client timeouts and requests that
never reach the service, which is why impact is best counted where users meet the service (the load balancer, the
client) and stated with its source and method (practice). Prometheus's `increase()` over the window gave
354 to 355 (A), 659 (B) and 541 to 546 (C): it extrapolates from the first and last samples to the window's edges, here a little above the counter
difference (G4). The service exports its failure counter from the start, at 0; a series that only appears with the
first error is missed by `rate()` and `increase()` until it has two samples, which undercounts the first scrape
interval of an incident and delays the alert slightly (an earlier version of the lab showed both). Initialising
label values to zero avoids it (Prometheus's instrumentation guidance on missing metrics). Expressed against the
SLO, the incidents used 0.07% to 0.12% of a 30-day 99% budget at the measured request rate (computed), which is how
an error-budget policy (G1) decides whether an incident changes the team's priorities.

### Roles: who does what (documentation)

The Google SRE book adapts the incident command system used by emergency services, with a clear separation of
roles (chapter 14); the "does not" column adds PagerDuty's incident commander guidance and practice:

| Role | Does (SRE book) | Does not (PagerDuty and practice) |
|---|---|---|
| Incident commander (IC) | Holds the high-level state, structures the response and assigns responsibilities, holds every role not delegated, removes roadblocks; keeps the living incident document, its most important responsibility | Perform remediations, check graphs or investigate logs (PagerDuty) |
| Operations lead | Works with the IC applying operational tools; the operations team is the only group modifying the system | Make changes nobody else knows about (practice) |
| Communications | Periodic updates to the response team and stakeholders; may keep the incident document current | Speculate about causes in public (practice) |
| Planning | Longer-term issues: filing bugs, handoffs, ordering food, tracking how the system diverged from normal | Fix (practice) |

PagerDuty's guide adds roles for larger incidents: a deputy who supports the IC, a scribe, subject matter experts,
and customer and internal liaisons. It also says the IC does not need deep technical knowledge of the system, and
gives working habits (documentation): give each task to a named person with a time box ("I'll come back to you
for an answer in 3 minutes"), state decisions without ambiguity, ask whether there are strong objections and then
decide, and prefer a wrong decision to none. The SRE workbook frames the IC's job as the "three Cs": coordinate,
communicate and control. Handing over command is explicit: the SRE book has the outgoing commander say that the
other person is now the commander and wait for acknowledgement, then tell everyone.

**Declare early.** The SRE book's chapter gives its author team's guideline: an event is an incident if a second
team is needed, if the outage is visible to customers, or if an hour of concentrated analysis has not solved it,
and declaring early and closing quickly beats starting the process hours in; the workbook says to declare early and
often (documentation). **Severity** sets the response: PagerDuty's scale runs from SEV-1 (critical, public
notification, executives involved) to SEV-5, counts SEV-1 and SEV-2 as major incidents, and says to pick the higher
level when unsure and not to debate severity during the call (documentation). Useful definitions are specific, for
example a share of users or of revenue affected (practice).

**Communication (practice).** One incident channel and one incident document; updates on a fixed cadence that say
what is known, what is being done, what users should do and when the next update comes; a separate channel for
stakeholders; a status page for customers, written by the communications role and approved by the IC, with
templates prepared in advance; and, after a customer-visible incident, a short customer-facing summary, and SLA
credits where a contract defines them.

**Special cases (practice).**

- **Security incidents** change the priorities: a restricted channel, the security team and often legal involved,
  and evidence preserved before restoring (do not wipe a compromised host to "restore service"); regulations can
  set notification deadlines, such as the GDPR's 72 hours for notifying the supervisory authority of a personal
  data breach.
- **A third party or cloud provider is down:** mitigation is on your side (fail over, degrade, queue, turn off the
  dependent feature), communication says whose outage it is, and the postmortem asks why one provider's failure
  became yours.
- **Concurrent incidents** each get their own IC and channel; a planning role or a coordinator watches for shared
  causes.
- **Mitigated versus resolved:** close the incident when the service is stable and the remaining work is in
  tickets; say which of the two it is in the last update.

### Postmortems that change something (documentation and practice)

The SRE book lists common triggers for a postmortem (documentation): user-visible downtime or degradation beyond a
threshold, any data loss, on-call intervention such as a rollback or rerouting traffic, a resolution time above a
threshold, and a monitoring failure, usually meaning a person found the problem first; any stakeholder may ask for
one, and the criteria are set before incidents happen. PagerDuty requires one for every SEV-1 and SEV-2
(documentation). All three of the lab's scenarios meet the intervention trigger; near misses, where something
almost went wrong, are worth the same review (practice).

**Blameless.** In the SRE book's words a blameless postmortem looks for contributing causes "without indicting any
individual or team", and assumes people acted with good intentions on the information they had (chapter 15). The
reason is practical: people who fear blame hide the facts that explain the outage. Blameless is not consequence-free
for systems: the postmortem names what in the system let a person's ordinary action cause harm.

**The sections**, as the SRE book's example postmortem (appendix D) uses them (documentation): summary, impact,
root causes, trigger, resolution, detection, action items, lessons learned (what went well, what went wrong, where
we got lucky) and a timeline. The lab's drafts fill only what the records can support (impact, timeline, detection,
evidence, the response steps) and leave the rest marked TO WRITE: a script cannot know what made the dependency
fragile or why the runbook put rollback first.

**Action items** are where postmortems succeed or fail. The workbook's critique of a bad example (documentation):
action items that are mostly mitigative and not preventive, that all carry the same priority, that use vague verbs
like "improve" and "make better", that have no tracking bug, and one that targets a person. A real action item
(practice):

- names a concrete change ("page on the dependency's error ratio", not "improve monitoring");
- has a type (prevent, mitigate, detect, and in the workbook's good example also investigate and repair), a priority
  that reflects its importance relative to the others, one owner and a ticket in the team's normal tracker;
- has a due date, and is reviewed until it is done or explicitly dropped, with the reason recorded.

For the drill's scenario B, examples would be: make the recommendations feature fail open (prevent: the checkout
should not fail when an optional dependency does); put "read the latest errors and the change log" beside the
rollback in the runbook (mitigate); alert on the dependency's own error ratio (detect). They are examples for this
drill, not the lab's output.

**Timing and follow-through (documentation and practice).** PagerDuty's process schedules the postmortem meeting
within 3 calendar days for a SEV-1 and 5 business days for a SEV-2 (documentation). Many organisations review
postmortems in a regular forum, track action-item completion as a metric, and read them across teams, because the
same contributing factor shows up in different services (practice).

**Root cause, singular (practice).** Complex outages usually have several contributing factors and a trigger;
"root cause: human error" ends the investigation exactly where it should start. Five-whys can help a group dig, but
following a single chain tends to stop at one cause; John Allspaw's essay "The Infinite Hows" argues for asking how
the outage happened rather than why. Ask what made the outage possible, what made it worse, and what made it
shorter. The SRE workbook's incident response chapter also has a case where mitigation stopped the impact on three
separate occasions but only finding the root cause stopped it recurring, which is when root-causing becomes the
priority (documentation).

## Hands-on

```bash
bash labs/14-slo-burn-rate/run-g11.sh                  # about 10 minutes; needs Docker, curl and Python
ACK=60 VERIFY=30 READ=40 bash labs/14-slo-burn-rate/run-g11.sh   # other parameters; KEEP=1 keeps the containers
```

What the lab used:

```text
service   GET /checkout, /metrics, /admin/deploy?version=, /admin/dependency?fail=, /admin/feature?on=,
          /events (change log), /errors (messages, counts, first and last time)
client    RATE requests per second against fixed deadlines; GET /results?since=&until=
Prometheus recording rules sli:errors:ratio_rate1m, sli:errors:ratio_rate10s; alert CheckoutBurnRateFast
          (both above 14.4 x 1%); raw samples (expr[Ns]) for the timeline; ALERTS
Alertmanager group_wait 5s; the G10 receiver (GET /notes with startsAt and endsAt, /now)
outputs   drill-A/B/C.json, timeline-A/B/C.txt, postmortem-A/B/C.md in the work folder
```

Break-it exercises (predict first):

1. Change the bad version to fail one request in ten (`n % 10`). Does scenario A page at all? Which alert should?
2. Run with `ACK=120`. How do the failed requests in A grow, and what share of the incident is now response time?
3. Run with `VERIFY=5`. What does the responder conclude after the rollback in scenario A, which really works, and
   what does it do next?
4. Run with `READ=40`. Does scenario C still beat B? Work out the break-even reading time first.
5. Write the three action items for scenario B in the draft's table, with types, owners and tickets, and ask
   someone to criticise them using the workbook's list.

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Everyone debugging, nobody deciding | No incident commander, or the IC is also fixing | Many parallel changes; no single owner of the state | Name an IC at once; the IC hands off hands-on work |
| Two fixes collide | Several people changing the system | Change log with unexplained entries | Only ops changes the system; changes announced in the channel |
| The rollback "fixed" it but errors continue | Mitigation not verified; the recent deploy was not the cause | SLI unchanged after the step | Verify each step against the SLI with a known window; next step quickly |
| A working fix is undone | Verification shorter than the SLI needs to show it | The SLI recovers after the next step was taken | Know the SLI's response time (the drill's working rollback showed after about 8 s) |
| Hours spent on root cause while users fail | Diagnosis before mitigation | Long gap between page and first mitigation | Stop the impact first; root cause in the postmortem |
| Stakeholders flood the channel | No communications role or update cadence | Repeated "any update?" | Updates on a clock with the next update time; a separate stakeholder channel |
| The same incident happens again | Action items vague, unowned or untracked | Old postmortem with open items | Action items with owner, ticket, due date and review |
| Postmortem argues about impact | Impact taken from a graph, not counted | Different numbers from different people | Count from the request records; state source and method |
| People hide what they did | Blame culture | Thin timelines, missing actions | Blameless reviews; focus on system conditions |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Roll back first | Fast, reversible, often right after a deploy | Wrong when the change is unrelated; can hide the bug; not every change rolls back (schema, data) |
| Feature flags as mitigation | Fine-grained, instant | Only for what is behind a flag; flag debt |
| Diagnose first | The fix addresses the cause | Users keep failing while you think |
| Mitigate and diagnose in parallel | Neither waits for the other | Needs two people and a commander to keep them apart |
| Formal incident roles | Clear decisions, less chaos at scale | Overhead for small incidents; needs practice to work |
| Declaring incidents often | Practice, early coordination | Fatigue if every blip is an incident; tune the criteria |
| Detailed postmortem for every incident | Learning | Time; a lighter template for small incidents keeps the habit |

## Production concerns

- **Practise.** The SRE book's advice is to use the process routinely and rotate roles. Game days and drills,
  like the lab's, keep the mechanics familiar; a real incident is a bad time to learn the paging tool.
- **Runbooks as code.** Keep runbooks next to the service, link them from alerts (G10), keep the first steps safe
  and reversible, and write down how long each step takes to show in the SLI.
- **Change log.** A single place that shows deploys, flag changes and config changes with times; responders
  read it first, and the postmortem's timeline starts there.
- **Metrics with care (documentation and practice).** Each incident's time to detect, acknowledge and mitigate
  belongs in its postmortem; averages of them across incidents, such as mean time to recovery, are poorly suited
  for decisions or trend analysis, as Štěpán Davidovič's report "Incident Metrics in SRE" (Google, 2021) shows with
  simulation (documentation). Counts such as repeat incidents and action items closed are steadier signals
  (practice). DORA's delivery metric is "failed deployment recovery time", formerly "time to restore service", and
  covers failed deployments only (E10).
- **Escalation.** Paging tools escalate to a secondary after a timeout; the IC escalates to other teams and subject
  matter experts on purpose, through their own on-call (PagerDuty's internal liaison).
- **Follow-through.** Action items in the normal backlog with priorities, a periodic review of open items, and
  postmortems shared beyond the team.
- **People.** Long incidents need handoffs and rest; the planning role arranges them, and teams in several time
  zones hand incidents over between sites, as the SRE book's example incident does. After a bad incident, the
  people involved come first.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "The incident commander should be the most senior engineer." | The IC coordinates and decides; the best debugger is usually more useful doing operations. |
| "First find the root cause, then fix it." | Stop the impact first; the drill's flag fixed scenario B without knowing why the dependency failed. |
| "We rolled back, so it is fixed." | A mitigation is a hypothesis until the SLI says otherwise; in scenario B the rollback changed nothing. |
| "Always read the logs before acting." | Reading costs time at the outage's error rate; with two people, act and read in parallel. |
| "Blameless means nobody is accountable." | People are accountable for learning and for action items; the postmortem does not punish the person closest to the trigger. |
| "The postmortem is done when the document is written." | It is done when its action items are done or explicitly dropped. |
| "Every incident has one root cause." | Most have several contributing factors and a trigger. |
| "MTTR measures how good we are at incidents." | Averages over very different incidents are too noisy for decisions or trends; look at each incident's stages and at repeat incidents. |

## Interview section

### Say it out loud (about 60 seconds)

> When I am paged I acknowledge, check the user-facing impact, and declare an incident early if a customer sees it
> or a second team is needed. Someone takes the incident commander role: they hold the state, assign tasks with time
> boxes, decide, and do not fix anything themselves; operations people change the system, a communications person
> sends updates on a clock, and someone keeps the timeline. We stop the impact before we look for the root cause,
> and we verify every mitigation against the SLI. In a lab drill, rolling back a bad deploy showed in the
> 10-second error ratio within about eight seconds; with a dependency failure right after an unrelated deploy, the
> same rollback did nothing, and a wrong step costs the whole verification window at the outage's error rate, so
> with two people I would roll back and read the errors in parallel. Afterwards we write a blameless postmortem
> with the impact counted from request records, a timeline, contributing factors, and action items that each have
> a type, an owner, a ticket and a date, and we track them until they are done.

### Fundamental

**Q1. What does an incident commander do, and what do they not do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Separation of coordination from hands-on work.

**Strong answer.** The IC holds the overall picture and makes the decisions, what the SRE workbook calls the three
Cs: coordinate, communicate, control. They assign roles (operations, communications, scribe or planning), give each
task to a named person with a time box, collect input, ask for strong objections, decide, and keep the living
incident document and everyone aligned on the current state and the next step. By default they hold every role
they have not delegated. They do not debug, read logs or change the system, because the moment they do, nobody is
coordinating. They hand over command explicitly, with an acknowledgement, and announce it. Deep knowledge of the
system is not required; PagerDuty's guide says so outright.

**Follow-ups.** *Small incident, one engineer?* They are IC and ops at once, and should hand IC to someone as soon
as a second person joins. *Senior person joins and starts giving orders?* The IC stays unless command is explicitly
handed over.

</details>

**Q2. Mitigate first or find the root cause first?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Priorities during an outage, and judgement about when they bend.

**Strong answer.** Mitigate first: restore the user experience with the fastest safe, reversible action (roll back,
turn off a feature, shift traffic, add capacity), preserve the evidence, and find the root cause afterwards. Two
caveats. A mitigation is a hypothesis, so I verify it against the SLI over a window I know: in a lab drill, rolling
back an unrelated deploy did nothing, and the wrong step cost the full verification window at the outage's error
rate before the next step worked. And looking at the evidence first pays only when it is faster than being wrong,
so with two people I act and read in parallel. Root cause comes first when mitigation keeps failing or the problem
keeps returning, when no safe mitigation exists, or when a wrong one could make things worse, such as data
corruption, where stopping writes may be the mitigation.

**Follow-ups.** *What if the rollback is not possible (a schema change)?* Roll forward with a fix or turn off the
code path; this is why E11's expand-and-contract matters. *How long do you wait after a mitigation?* About as long
as the SLI takes to show a working fix, plus a margin.

</details>

### Senior

**Q3. What makes a postmortem action item real?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Whether postmortems change anything.

**Strong answer.** It is a specific change, not a wish ("alert on the dependency's error ratio" rather than
"improve monitoring"); it has a type (prevent, mitigate, detect), a priority that reflects its importance relative
to the others, a single owner, a ticket in the team's normal tracker and a due date; and someone reviews open items
until they are done or explicitly dropped with a reason. The set should include prevention, not only faster
mitigation, and never target a person ("train people not to run bad commands" is not an action item; making the
command safe is). The SRE workbook lists exactly these failure modes in its bad example: mostly mitigative items,
equal priorities, vague verbs, no tracking bug, and an item aimed at a person.

**Follow-ups.** *How do you make sure they get done?* Track completion as a metric, review open items in a regular
forum, and escalate items that keep slipping. *Too many items?* Prioritise; a few done beat many open.

</details>

**Q4. You are paged; a deploy went out ten minutes ago; you roll it back and the errors continue. What now?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Verification, evidence and moving on from a wrong hypothesis.

**Strong answer.** The rollback was a reasonable first hypothesis, and the SLI says it was wrong, so I stop treating
the deploy as the cause and look at the evidence I skipped: the latest error messages, the dependency dashboards,
and the change log for non-deploy changes (flags, config, infrastructure, a dependency's own deploys). Then I take
the next mitigation that matches the evidence, such as turning off the feature that calls the failing dependency,
and verify again. I keep the incident channel updated that the rollback did not help, so nobody else acts on that
assumption. In a lab drill exactly like this, the wrong rollback cost the verification window at the outage's
error rate, and turning off the feature fixed it. In the postmortem the runbook gets the errors and the change log
beside the rollback step.

**Follow-ups.** *Roll the deploy forward again?* Not during the incident: it is another change while you are still
verifying; keep the system stable and roll forward through the normal pipeline after resolution. *How do you know
the window to wait?* From the SLI's definition and past incidents: the drill's working rollback showed in the
10-second ratio after about eight seconds.

</details>

### Staff

**Q5. You are asked to set up incident management for a 200-engineer company. What do you put in place?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Designing the system around incidents, not just running one.

**Strong answer.** Definitions first: severity levels with specific examples (share of users, revenue, data), and
criteria for declaring an incident and for requiring a postmortem, written before they are needed. Then roles: a
trained pool of incident commanders separate from the on-call engineers, a communications role and a scribe for
major incidents, explicit handoffs, and separate handling for security incidents with security and legal involved.
Tooling: paging with escalation (G10), a single incident channel and document created by a bot, a change log that
shows deploys and flags, a status page with templates. Practice: game days and drills like a scripted fault in
staging, rotating roles. Learning: blameless postmortems on a template with counted impact and typed, owned, tracked
action items; a regular review forum; and each incident's stages (detect, acknowledge, mitigate) reviewed in its
postmortem, with repeat incidents and action-item completion as the program's signals rather than a mean time to
recovery, which Google's incident-metrics report shows is too noisy for trends. Finally, culture: leaders who reward reporting
incidents early and treat postmortems as learning.

**Follow-ups.** *How do you know it works?* Fewer repeat incidents, shorter detection and mitigation stages, action
items closed, and people volunteering to be IC. *A cloud provider's outage takes you down?* Mitigate on your side
(fail over, degrade), say whose outage it is, and ask in the postmortem why one provider's failure became yours.

</details>

### Behavioural: "Tell me about an incident you handled" (a template, not an answer)

This handbook does not invent experience. Prepare your own story in this shape, from a real incident, and check
every fact against the postmortem or your notes:

- **Situation:** the service, what users saw, the scale (counted impact if you have it), your role.
- **Task:** what you were responsible for (on-call, IC, subject matter expert).
- **Actions:** how you were alerted; the first mitigation and how you verified it; what did not work and how you
  noticed; how you coordinated and communicated; when you declared and handed over.
- **Result:** time to mitigate, impact, and what changed afterwards: the action items you owned and whether they were
  done.
- **Reflection:** one thing you would do differently, stated without blaming anyone.

If you have not led an incident, say so and use a drill (such as this lab), a game day or an incident you observed,
and say which it was.

## One-screen cheat sheet

| | |
|---|---|
| Declare early | customer-visible, a second team needed, or unsolved after an hour (SRE book); "early and often" (workbook) |
| Roles | IC (coordinate, communicate, control; does not fix), ops (only ones changing the system), comms (updates on a clock), planning or scribe |
| IC habits | named owner + time box per task; "any strong objections?"; decide; explicit handoff; living incident document |
| Priorities | stop the impact, restore service, preserve evidence; root cause later unless mitigation keeps failing |
| Verify | every mitigation against the SLI; a wrong step costs the verification window x the error rate |
| Detection (measured) | fault to page 22.5 to 23.0 to 31.6 to 32.0 s in the drill; the long window crosses after about W x T / e, then group_wait |
| Impact (measured) | client's failures = Prometheus counter difference; `increase()` extrapolates; export counters from 0 |
| Postmortem triggers | user-visible impact, data loss, on-call intervention, long resolution, monitoring failure; every SEV-1/2 (PagerDuty) |
| Action items | concrete; type, priority, owner, ticket, due date; tracked to done; never "a person" |

## Self-check

1. Name four incident roles and the one thing the incident commander should not do.
2. Why can a rollback "fix" an incident without fixing it, and how do you notice quickly?
3. A page uses a 1-hour and a 5-minute window and a 14.4x threshold on a 99.9% SLO. Roughly how long after a total
   outage does it fire, and after an outage that fails 2% of requests?
4. "Root cause: engineer ran the wrong command. Action item: retrain the engineer." What is wrong?
5. What does the drill's postmortem draft leave empty, and why?

<details markdown="1"><summary>Answers</summary>

1. Incident commander, operations, communications, planning or scribe (also subject matter experts, liaisons); the
   IC should not debug or change the system.
2. The change rolled back may not be the cause (scenario B); verify against the SLI over the time it takes to show a
   working fix, and take the next step if it did not move.
3. Threshold T = 14.4 x 0.1% = 1.44%; both windows must cross, and they run in parallel. Total outage (e = 100%): the
   1-hour window crosses after 60 x 0.0144 = about 0.9 min (52 s; the 5-minute window after about 4 s), plus up to
   an evaluation interval, any `for`, and group_wait. At e = 2%: about 60 x 1.44 / 2 = 43 min (the 5-minute window
   crosses after about 3.6 min) (computed).
4. It blames a person, stops at the trigger, and the action item does not change the system; ask what made the
   command possible and harmful, and make it safe (validation, guard rails, review).
5. Summary, contributing factors, what went well or badly, and the action items' content: a script has the records
   but not the context, and the handbook does not invent it.

</details>

## Sources

- Google SRE book, chapter 14 "Managing Incidents" (roles, the living incident document, handoffs, when to declare,
  best practices) and chapter 15 "Postmortem Culture: Learning from Failure" (triggers, blamelessness).
  <https://sre.google/sre-book/managing-incidents/>, <https://sre.google/sre-book/postmortem-culture/>; example
  postmortem (appendix D) <https://sre.google/sre-book/example-postmortem/>
- Google SRE workbook: "Incident Response" (the three Cs, declaring early and often, mitigation before root cause)
  and "Postmortem Culture: Learning from Failure" (a bad and a good example postmortem, action item failure modes).
  <https://sre.google/workbook/incident-response/>, <https://sre.google/workbook/postmortem-culture/>
- PagerDuty Incident Response documentation (roles, incident commander training including verification and
  time-boxed tasks, severity levels, postmortem process). <https://response.pagerduty.com/>
- Štěpán Davidovič, "Incident Metrics in SRE" (Google, O'Reilly, 2021). <https://sre.google/resources/practices-and-processes/incident-metrics-in-sre/>
- Prometheus instrumentation guidance (avoid missing metrics) <https://prometheus.io/docs/practices/instrumentation/>;
  Prometheus v3.16.0 recording and alerting rules; Alertmanager v0.35.0 (see G10's sources).
- GDPR, Article 33 (notification of a personal data breach to the supervisory authority).
  <https://eur-lex.europa.eu/eli/reg/2016/679/oj>
- Lab: `labs/14-slo-burn-rate/run-g11.sh`, `incident/app.py`, `incident/client.py`, `incident/drill.py`, runs 5 and 6.
