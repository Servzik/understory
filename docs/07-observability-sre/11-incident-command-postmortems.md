# G11 Incident command and postmortems

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-25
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

Most of an outage's cost is decided in its first half hour: how fast someone is paged, whether anyone takes charge,
whether the first action helps, and whether people outside the response know what is going on. Afterwards, the
postmortem decides whether the same outage happens again. Interviewers ask "what does an incident commander do?",
"mitigate or find the root cause first?" and "what makes an action item real?", and almost always "tell me about
an incident you handled". Much of incident management is process, which a lab cannot measure; what it can measure
is time and impact. The lab runs a checkout service under steady load, injects three faults, pages through
Prometheus and Alertmanager, lets a scripted responder follow a runbook, and builds the timeline, the impact and a
postmortem draft from four independent records.

## Mental model

```text
 detect     symptom alert (SLO burn) -> page;     time: fault -> alert window fills -> group_wait -> page
 respond    acknowledge, declare an incident early, open one channel and one incident document
 command    incident commander (decides, delegates, keeps the state; does not fix)
            ops / subject matter experts (change the system)   comms (updates on a clock)   scribe (timeline)
 mitigate   stop the bleeding first: roll back, turn off a feature, shift traffic, add capacity;
            each step is a hypothesis: verify it against the SLI, then take the next one
 resolve    service healthy and stable; preserve the evidence (logs, change log, graphs)
 learn      blameless postmortem: impact, timeline, contributing factors, trigger; action items with
            type, priority, owner, ticket, due date; reviewed, shared, tracked to done
```

## How it actually works

### The lab

The lab script ([lab page](../labs/slo-burn-rate.md), `run-g11.sh` in `labs/14-slo-burn-rate`) runs a checkout
service (`incident/app.py`) that fails one request in three while a bad version is deployed, and one in two while
its recommendations dependency fails and the recommendations feature is on. A client (`incident/client.py`) sends
20 requests a second against fixed deadlines and records every result. Prometheus v3.16.0 (scrape and rules every
2 s) evaluates G2's fast-burn page with the windows shortened for the lab (1 m and 10 s instead of 1 h and 5 min;
SLO 99%, threshold 14.4 x 1% = 0.144), and Alertmanager v0.35.0 (group_wait 5 s, clustering off) sends the page to
the G10 receiver. `incident/drill.py` plays the on-call engineer: it injects the fault, waits for the page,
acknowledges a fixed 20 s later (a lab parameter, not a measurement), and follows a two-step runbook: roll back a
deploy from the last 30 minutes, then turn off non-critical features, verifying each step by the 10 s error ratio
(below the threshold within 20 s, the time the 10 s window, a scrape and an evaluation need to turn over). Three
scenarios:

- **A:** a bad deploy.
- **B:** a harmless deploy, then 40 s later the recommendations dependency fails.
- **C:** the same fault as B, but the responder reads the most recent error message before choosing a step.

Figures are from run 3 (5 of 5 checks passed in each); runs 1 to 2 were of earlier versions (the lab page lists what they taught). The responder is a
script: the lab measures the mechanics of an incident (where the time goes, what each step costs, how impact is
counted), not how people behave under pressure.

### Where the minutes went: detection (measured)

Scenario A's timeline from one run, built from the service's change log, the client's record, Prometheus and the
receiver (UTC, offsets from the fault):

```text
10:56:27.73     +0.0 s  fault        deploy v2 (the fault)
10:56:27.78     +0.0 s  client       first failed request
10:56:30.73     +3.0 s  prometheus   first scrape that shows the new errors
10:56:34.73     +7.0 s  prometheus   10 s error ratio above 0.144
10:56:56.73    +29.0 s  prometheus   1 m error ratio above 0.144
10:56:56.73    +29.0 s  prometheus   CheckoutBurnRateFast firing
10:57:01.46    +33.7 s  alertmanager page received
10:57:21.48    +53.7 s  client       last failed request
10:57:21.55    +53.8 s  responder    acknowledges the page (20 s after it, a lab parameter)
10:57:21.55    +53.8 s  runbook 1    roll back v2 to v1
10:57:28.73    +61.0 s  prometheus   CheckoutBurnRateFast no longer firing
10:57:29.72    +62.0 s  verify       error ratio below the threshold
10:57:31.47    +63.7 s  alertmanager resolved notification received
(run 3)
```

Fault to page took 34 s in scenario A and 23 to 24 s in scenarios B and C:

| Stage | A (1 in 3 fail) | B, C (1 in 2 fail) |
|---|---|---|
| First scrape that shows the errors | 3 s | 1 to 2 s |
| 10 s error ratio above the threshold | 7 s | 4 to 5 s |
| 1 m error ratio above the threshold, alert firing | 29 s | 19 to 20 s |
| Firing to page received (group_wait) | 5 s | 4 s |

Almost all of the detection time was the long window filling. With an error ratio *e* held from the fault, a
window of length *W* crosses a threshold *T* after about *W* x *T* / *e* (computed): 60 x 0.144 / 0.33 = 26 s for A
and 17 s for B, plus up to a scrape and an evaluation. So the same page fires sooner for a worse outage, and an
outage whose error ratio stays below 14.4% never triggers this page at all: that is the slow-burn alert's job
(G2). With the production windows of 1 hour and 5 minutes the same arithmetic gives minutes, not seconds. The
response side is set by people: here a fixed 20 s to acknowledge; in a real rotation the paging tool's time to
acknowledge (G10).

### Mitigate first, and verify (measured)

| Scenario | Steps taken | Fault to mitigation | Failed requests | Share of a 30-day 99% budget |
|---|---|---|---|---|
| A: a bad deploy | rollback (verified) | 54 s | 359 of 1421 | 0.069% |
| B: unrelated deploy, then a failing dependency | rollback (no effect), then feature off (verified) | 64 s | 639 of 1622 | 0.123% |
| C: as B, errors read first | feature off (verified) | 45 s | 446 of 1237 | 0.086% |

In scenario A the runbook's first step was right: the rollback stopped the errors at once (the last failed
request was the one sent just before it), and the 10 s ratio confirmed it within seconds. In scenario B the most
recent change was a harmless deploy, and the same runbook rolled it back. The verification showed no improvement
after 20 s, so the responder took the next step, and turning the feature off worked. The wrong first step cost
203 failed requests, the 20 s verification time at the fault's error rate. In scenario C the responder
spent no measurable time reading the most recent error message, which named the dependency, and went straight to
the flag: 446 failed requests instead of 639. The C-versus-B difference is mostly the 20 s
verification of the wrong step (computed: 20 s x 20 requests per second x 1/2 = 200).

The lessons are general (practice), and they match the Google SRE book's priority to stop the bleeding, restore
service and preserve the evidence (documentation):

- **Mitigate before you root-cause.** Rolling back, turning off a feature, draining a zone or adding capacity
  restores service without understanding the bug; the understanding can wait for the postmortem. In scenario B
  nobody needed to know why the dependency failed to stop the errors.
- **A mitigation is a hypothesis.** "We rolled back" is not "we are fixed". Check each step against the
  user-facing SLI over a window you know the length of, and move on quickly when it did not help. A recent deploy
  is the most likely cause, not a certain one.
- **Look at the evidence for a minute first.** The error messages, the change log and the dashboards usually
  point at one of the runbook's steps. Scenario C read one error message; in real incidents the evidence is
  messier, and the point is to choose the first mitigation, not to finish the diagnosis.
- **Preserve the evidence.** The lab kept the change log, the error messages with counts and times, the client's
  record and Prometheus's series; the postmortem's facts came from them.

### Impact from the records (measured)

Impact is the postmortem's first fact and often its most disputed one. In every scenario the client's record of
failed requests and the difference of Prometheus's failure counter between the fault and the end agreed within a
request or two (A: 359 client, 359 Prometheus). Prometheus's `increase()` over the same window gave
350, because it extrapolates to the window's edges (G4). Impact numbers belong in the postmortem with their
source and method: "N of M requests failed, from the load balancer's logs" settles arguments that a graph does not.
Expressed against the SLO, the incidents used 0.07% to 0.12% of a 30-day 99% budget at the drill's traffic
(computed from the measured failures), which is how an error-budget policy (G1) decides whether this incident
changes the team's priorities.

### Roles: who does what (documentation)

Large incidents fail on coordination more often than on technology. The Google SRE book adapts the incident command
system used by emergency services, with a clear separation of roles (paraphrased from its chapter 14):

| Role | Does | Does not |
|---|---|---|
| Incident commander (IC) | Holds the overall state, assigns roles and tasks, makes decisions, holds every role not delegated, removes roadblocks | Change the system, read logs, chase graphs |
| Operations lead and subject matter experts | Change the system: the only people who do during the incident | Change things nobody else knows about |
| Communications lead | Regular updates to responders and stakeholders; keeps the incident document current | Speculate about causes in public |
| Planning lead (and scribe) | Longer-term work: bugs, handoffs, tracking how the system diverged from normal; the timeline | Fix |

PagerDuty's public incident response guide uses similar roles (incident commander, deputy, scribe, subject matter
experts, customer and internal liaisons) and is blunt about the commander: they should not perform remediations,
check graphs or investigate logs, and they do not need deep technical knowledge of the system (documentation). The
same guide gives the IC's working habits (documentation): assign each task to a named person with a time box ("I'll
come back to you in 3 minutes"), state decisions without ambiguity, poll for strong objections and then decide, and
prefer a wrong decision to none. Handing command over is explicit: the SRE book has the outgoing commander say
that the other person is now the commander and wait for acknowledgement, then tell everyone.

**Declare early.** The SRE book's guideline treats an event as an incident if a second team is needed, if the
outage is visible to customers, or if an hour of concentrated analysis has not solved it, and argues that declaring
early and closing quickly beats starting the process hours in (documentation). **Severity** sets the response:
PagerDuty's scale runs from SEV-1 (critical, public notification, executives involved) down to SEV-5, treats anything
above SEV-3 as a major incident, and says to pick the higher level when unsure and not to debate severity during the
call (documentation).

**Communication (practice).** One incident channel and one incident document; updates on a fixed cadence that say
what is known, what is being done, what users should do and when the next update comes; a status page for
customers, written by the communications role and approved by the IC; and a clear "resolved" with what remains
(monitoring, follow-ups).

### Postmortems that change something (documentation and practice)

The SRE book lists common triggers for a postmortem (documentation): user-visible downtime or degradation beyond a
threshold, any data loss, on-call intervention such as a rollback or rerouting traffic, a resolution time above a
threshold, and a monitoring failure, usually meaning a person found the problem first; any stakeholder may ask for
one, and the criteria are set before incidents happen. All three of the lab's scenarios meet the intervention
trigger.

**Blameless.** In the SRE book's words a blameless postmortem looks for contributing causes "without indicting any
individual or team", and assumes people acted with good intentions on the information they had (chapter 15). The
reason is practical: people who fear blame hide the facts that explain the outage. Blameless is not consequence-free
for systems: the postmortem names what in the system let a person's ordinary action cause harm.

**The sections**, as the SRE book's example postmortem (appendix D) uses them (documentation): summary, impact,
root causes, trigger, resolution, detection, action items, lessons learned (what went well, what went wrong, where
we got lucky) and a timeline.
The lab's drafts fill only what the records can support (impact, timeline, detection, evidence, the response steps)
and leave the rest marked TO WRITE: a script cannot know what made the dependency fragile or why the runbook put
rollback first.

**Action items** are where postmortems succeed or fail. The workbook's critique of a bad example (documentation):
action items that are mostly mitigative and not preventive, that all carry the same priority, that use vague verbs
like "improve" and "make better", that have no tracking bug, and one that targets a person. A real action item
(practice):

- names a concrete change ("page on the dependency's error ratio", not "improve monitoring");
- has a type (prevent, mitigate, detect), a priority, an owner and a ticket in the team's normal tracker;
- has a due date, and is reviewed until it is done or explicitly dropped, with the reason recorded.

For the drill's scenario B, examples would be: make the recommendations feature fail open (prevent, the checkout
should not fail when an optional dependency does); put "read the latest errors and the change log" before rollback
in the runbook (mitigate); alert on the dependency's own error ratio (detect). They are examples for this drill,
not the lab's output.

**Timing and follow-through (documentation and practice).** PagerDuty's process schedules the postmortem meeting
within 3 calendar days for a SEV-1 and 5 business days for a SEV-2 (documentation). Many organisations review
postmortems in a regular forum, track action-item completion as a metric, and read them across teams, because the
same contributing factor shows up in different services.

**Root cause, singular (practice).** Complex outages usually have several contributing factors and a trigger;
"root cause: human error" ends the investigation exactly where it should start. Five-whys can help a group dig, but
following a single chain tends to stop at one cause. Ask instead what made the outage possible, what made it worse,
and what made it shorter.

## Hands-on

```bash
bash labs/14-slo-burn-rate/run-g11.sh          # about 9 minutes; needs Docker, curl and Python
ACK=60 bash labs/14-slo-burn-rate/run-g11.sh   # a slower acknowledgement; KEEP=1 keeps the containers
```

What the lab used:

```text
service   GET /checkout, /metrics, /admin/deploy?version=, /admin/dependency?fail=, /admin/feature?on=,
          /events (change log), /errors (messages, counts, first and last time)
client    20 requests per second against fixed deadlines; GET /results?since=&until=
Prometheus recording rules sli:errors:ratio_rate1m, sli:errors:ratio_rate10s; alert CheckoutBurnRateFast
          (both above 14.4 x 1%); ALERTS series; query_range for the timeline
Alertmanager group_wait 5s; the G10 receiver (GET /notes, /now)
outputs   drill-A/B/C.json, timeline-A/B/C.txt, postmortem-A/B/C.md in the work folder
```

Break-it exercises (predict first):

1. Change the bad version to fail one request in ten (`n % 10`). Does scenario A page at all? Which alert should?
2. Run with `ACK=120`. How do the failed requests in A grow, and what share of the incident is now response time?
3. In scenario B, shorten the verification to 5 s. What does the responder conclude after the rollback, and why is
   that wrong?
4. Make the client send 200 requests per second. Does the detection time change? Does the budget share?
5. Write the three action items for scenario B in the draft's table, with types, owners and tickets, and ask
   someone to criticise them using the workbook's list.

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Everyone debugging, nobody deciding | No incident commander, or the IC is also fixing | Many parallel changes; no single owner of the state | Name an IC at once; the IC hands off hands-on work |
| Two fixes collide | Several people changing the system | Change log with unexplained entries | Only ops changes the system; changes announced in the channel |
| The rollback "fixed" it but errors continue | Mitigation not verified; the recent deploy was not the cause | SLI unchanged after the step | Verify each step against the SLI with a known window; next step quickly |
| Hours spent on root cause while users fail | Diagnosis before mitigation | Long gap between page and first mitigation | Stop the bleeding first; root cause in the postmortem |
| Stakeholders flood the channel | No communications role or update cadence | Repeated "any update?" | Updates on a clock with the next update time; a separate stakeholder channel |
| The same incident happens again | Action items vague, unowned or untracked | Old postmortem with open items | Action items with owner, ticket, due date and review |
| Postmortem argues about impact | Impact taken from a graph, not counted | Different numbers from different people | Count from the request logs; state source and method |
| People hide what they did | Blame culture | Thin timelines, missing actions | Blameless reviews; focus on system conditions |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Roll back first | Fast, reversible, often right after a deploy | Wrong when the change is unrelated; can hide the bug; not every change rolls back (schema, data) |
| Feature flags as mitigation | Fine-grained, instant | Only for what is behind a flag; flag debt |
| Diagnose first | The fix addresses the cause | Users keep failing while you think |
| Formal incident roles | Clear decisions, less chaos at scale | Overhead for small incidents; needs practice to work |
| Declaring incidents often | Practice, early coordination | Fatigue if every blip is an incident; tune the criteria |
| Detailed postmortem for every incident | Learning | Time; a lighter template for small incidents keeps the habit |

## Production concerns

- **Practise.** The SRE book's advice is to use the process routinely and rotate roles. Game days and drills,
  like the lab's, keep the mechanics familiar; a real incident is a bad time to learn the paging tool.
- **Runbooks as code.** Keep runbooks next to the service, link them from alerts (G10), and keep the first steps
  safe and reversible; automate the steps that are always the same.
- **Change log.** A single place that shows deploys, flag changes and config changes with times; responders
  read it first, and the postmortem's timeline starts there.
- **Metrics with care.** Time to detect, acknowledge and mitigate, and action-item completion, are useful for
  trends; mean time to recovery across very different incidents says little, and DORA's delivery metrics measure
  recovery from failed deployments specifically (E10).
- **Customer communication.** A status page with an owner, templates prepared in advance, and a rule for when
  it is updated.
- **Follow-through.** Action items in the normal backlog with priorities, a periodic review of open items, and
  postmortems shared beyond the team.
- **People.** Long incidents need handoffs and rest; the planning role arranges them. After a bad incident, the
  people involved come first.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "The incident commander should be the most senior engineer." | The IC coordinates and decides; the best debugger is usually more useful doing operations. |
| "First find the root cause, then fix it." | Stop the bleeding first; the drill's flag fixed scenario B without knowing why the dependency failed. |
| "We rolled back, so it is fixed." | A mitigation is a hypothesis until the SLI says otherwise; in scenario B the rollback changed nothing. |
| "Blameless means nobody is accountable." | People are accountable for learning and for action items; the postmortem does not punish the person closest to the trigger. |
| "The postmortem is done when the document is written." | It is done when its action items are done or explicitly dropped. |
| "Every incident has one root cause." | Most have several contributing factors and a trigger. |
| "MTTR measures how good we are at incidents." | Averages over very different incidents mislead; look at the stages and the trend. |

## Interview section

### Say it out loud (about 60 seconds)

> When I am paged I acknowledge, check the user-facing impact, and declare an incident early if a customer sees it
> or a second team is needed. Someone takes the incident commander role: they hold the state, assign tasks with time
> boxes, decide, and do not fix anything themselves; operations people change the system, a communications person
> sends updates on a clock, and someone keeps the timeline. We mitigate before we root-cause, and we verify every
> mitigation. In a drill I ran, rolling back a bad deploy stopped the errors at once; with a dependency failure right
> after an unrelated deploy, the same rollback did nothing, the 10-second error ratio showed it within 20 seconds,
> and turning off the feature worked. Reading the latest error message first saved about 30% of the
> failed requests. Afterwards we write a blameless postmortem with the impact counted from request logs, a
> timeline, contributing factors, and action items that each have a type, an owner, a ticket and a date, and we
> track them until they are done.

### Fundamental

**Q1. What does an incident commander do, and what do they not do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Separation of coordination from hands-on work.

**Strong answer.** The IC holds the overall picture and makes the decisions: they assign roles (operations,
communications, scribe or planning), give each task to a named person with a time box, collect input, ask for
strong objections, decide, and keep everyone aligned on the current state and the next step. By default they hold
every role they have not delegated. They do not debug, read logs or change the system, because the moment they do,
nobody is coordinating. They hand over command explicitly, with an acknowledgement, and announce it. Deep knowledge
of the system is not required; PagerDuty's guide says so outright.

**Follow-ups.** *Small incident, one engineer?* They are IC and ops at once, and should hand IC to someone as soon
as a second person joins. *Senior person joins and starts giving orders?* The IC stays unless command is explicitly
handed over.

</details>

**Q2. Mitigate first or find the root cause first?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Priorities during an outage, and judgement about when they bend.

**Strong answer.** Mitigate first: restore the user experience with the fastest safe, reversible action (roll back,
turn off a feature, shift traffic, add capacity), preserve the evidence, and find the root cause afterwards. Two
caveats. A mitigation is a hypothesis, so I verify it against the SLI: in a drill, rolling back an unrelated deploy
did nothing for 203 failed requests before the next step worked. And I take a minute to look at the evidence
(the latest errors, the change log) to choose the first step: in the same drill, reading the latest error message
first went straight to the right mitigation. Diagnosis comes first only when no safe mitigation exists or when a
wrong mitigation would make things worse, such as data corruption, where stopping writes may be the mitigation.

**Follow-ups.** *What if the rollback is not possible (a schema change)?* Roll forward with a fix or turn off the
code path; this is why E11's expand-and-contract matters. *How long do you wait after a mitigation?* Long enough
for the SLI's window to turn over, which you should know.

</details>

### Senior

**Q3. What makes a postmortem action item real?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Whether postmortems change anything.

**Strong answer.** It is a specific change, not a wish ("alert on the dependency's error ratio" rather than
"improve monitoring"); it has a type (prevent, mitigate, detect), a priority that differs from the others, a single
owner, a ticket in the team's normal tracker and a due date; and someone reviews open items until they are done or
explicitly dropped with a reason. The set should include prevention, not only faster mitigation, and never target a
person ("train people not to run bad commands" is not an action item; making the command safe is). The SRE workbook
lists exactly these failure modes in its bad example: mostly mitigative items, equal priorities, vague verbs, no
tracking bug, and an item aimed at a person.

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
assumption. In a drill exactly like this, the wrong rollback cost the 20-second verification window, 203
failed requests, and turning off the feature fixed it. In the postmortem the runbook gets a step to read the errors
and the change log before rolling back.

**Follow-ups.** *Roll the deploy forward again?* Yes, once it is clear it was not the cause, to avoid a second
change later. *How do you know the window to wait?* From the SLI's definition: the drill used a 10-second ratio
and waited 20 seconds.

</details>

### Staff

**Q5. You are asked to set up incident management for a 200-engineer company. What do you put in place?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Designing the system around incidents, not just running one.

**Strong answer.** Definitions first: severity levels with examples, and criteria for declaring an incident and
for requiring a postmortem, written before they are needed. Then roles: a trained pool of incident commanders
separate from the on-call engineers, a communications role and a scribe for major incidents, and explicit
handoffs. Tooling: paging with escalation (G10), a single incident channel and document created by a bot, a change
log that shows deploys and flags, a status page with templates. Practice: game days and drills like a scripted
fault in staging, rotating roles. Learning: blameless postmortems on a template with counted impact and typed,
owned, tracked action items; a regular review forum; and metrics on the stages (time to detect, to acknowledge, to
mitigate) and on action-item completion rather than one mean time to recovery. Finally, culture: leaders who
reward reporting incidents early and treat postmortems as learning.

**Follow-ups.** *How do you know it works?* Fewer repeat incidents, shorter detection and mitigation stages, action
items closed, and people volunteering to be IC. *Small team?* The same ideas, lighter: one person can be IC and
comms, but the IC still does not debug.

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
| Declare early | customer-visible, a second team needed, or unsolved after an hour (SRE book) |
| Roles | IC (decides, does not fix), ops (only ones changing the system), comms (updates on a clock), scribe or planning |
| IC habits | named owner + time box per task; "any strong objections?"; decide; explicit handoff |
| Priorities | stop the bleeding, restore service, preserve evidence; root cause later |
| Verify | every mitigation against the SLI over a known window (drill: rollback of the wrong change cost 203 failures) |
| Detection (measured) | fault -> page 23 to 24 to 34 s in the drill; the long window filling dominated (about W x T / e) |
| Impact (measured) | client's failures = Prometheus counter difference; `increase()` extrapolates |
| Postmortem triggers | user-visible impact, data loss, on-call intervention, long resolution, monitoring failure |
| Action items | concrete; type, priority, owner, ticket, due date; tracked to done; never "a person" |

## Self-check

1. Name four incident roles and the one thing the incident commander should not do.
2. Why can a rollback "fix" an incident without fixing it, and how do you notice quickly?
3. A page uses a 1-hour window and a 14.4x threshold on a 99.9% SLO. Roughly how long after a total outage does it
   fire, and after an outage that fails 2% of requests?
4. "Root cause: engineer ran the wrong command. Action item: retrain the engineer." What is wrong?
5. What does the drill's postmortem draft leave empty, and why?

<details markdown="1"><summary>Answers</summary>

1. Incident commander, operations, communications, planning or scribe (also subject matter experts, liaisons); the
   IC should not debug or change the system.
2. The change rolled back may not be the cause (scenario B); verify against the SLI over its window, and take the
   next step if it did not move.
3. Threshold T = 14.4 x 0.1% = 1.44%. Total outage (e = 100%): 60 x 0.0144 = about 0.9 min, plus the short window
   and group_wait. At e = 2%: 60 x 1.44 / 2 = about 43 min (computed, assuming the short window also crosses).
4. It blames a person, stops at the trigger, and the action item does not change the system; ask what made the
   command possible and harmful, and make it safe (validation, guard rails, review).
5. Summary, contributing factors, what went well or badly, and the action items' content: a script has the records
   but not the context, and the handbook does not invent it.

</details>

## Sources

- Google SRE book, chapter 14 "Managing Incidents" (roles, command post, handoffs, when to declare, best
  practices) and chapter 15 "Postmortem Culture: Learning from Failure" (triggers, blamelessness).
  <https://sre.google/sre-book/managing-incidents/>, <https://sre.google/sre-book/postmortem-culture/>; example
  postmortem <https://sre.google/sre-book/example-postmortem/>
- Google SRE workbook: "Incident Response" and "Postmortem Culture: Learning from Failure" (a bad and a good
  example postmortem, action item failure modes). <https://sre.google/workbook/incident-response/>,
  <https://sre.google/workbook/postmortem-culture/>
- PagerDuty Incident Response documentation (roles, incident commander training, severity levels, postmortem
  process). <https://response.pagerduty.com/>
- Prometheus v3.16.0 recording and alerting rules; Alertmanager v0.35.0 (see G10's sources).
- Lab: `labs/14-slo-burn-rate/run-g11.sh`, `incident/app.py`, `incident/client.py`, `incident/drill.py`, run 3.
