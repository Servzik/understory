# Incident management

Questions on alert design, on-call health, incident command, communication and postmortems. Each entry has a
spoken answer, a follow-up chain and the weak answer to avoid. Entries are added with chapters G10 and G11.

---

### IM-01 Walk me through what happens between an alerting rule turning true and a phone ringing.

`SRE, Platform · fundamental · alerting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The alerting path end to end, and where time and volume come from.

**Strong spoken answer.** Prometheus evaluates the rule every evaluation interval; with `for`, the alert is
pending until the condition has held that long, then firing. Prometheus sends firing alerts to every
Alertmanager, again at most every resend delay (one minute), each with an end time a few minutes ahead.
Alertmanager walks its routing tree (the first matching child wins) and puts the alert in a group by the
route's `group_by` labels; the group's timers decide when to send (group_wait for the first notification,
group_interval for changes, repeat_interval for an unchanged group), and when the group is sent, inhibit rules
and silences remove muted alerts. The receiver, often a paging tool, handles schedules, acknowledgement and
escalation. In a lab with short timers, fifty instance alerts became one notification exactly group_wait
(5.0 seconds) after they started when grouped by service. Each stage adds delay: scrape and evaluation,
`for`, group_wait, and for an alert joining an open group, up to a whole group_interval.

**Follow-up chain.**

1. *Where would you look if a page came ten minutes late?* `for`, the evaluation interval, group_wait and
   group_interval on that route, and the alert's `activeAt` against the notification time.
2. *What if two Alertmanagers run?* Prometheus sends every alert to both (alerts are not gossiped); they share
   the notification log and silences, the second waits a peer timeout (15 s) and checks the log, so normally one
   notification goes out, at least once.

**Weak answer and red flags.** "Prometheus sends the page." Not knowing grouping or the timers.

**Chapter:** [G10](../07-observability-sre/10-alert-design-on-call.md#the-three-timers-measured).

</details>

### IM-02 Our on-call gets 40 pages a week and people are leaving the rotation. What do you do?

`SRE, Platform · senior · on-call`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Treating pager load as an engineering problem with data.

**Strong spoken answer.** I measure before changing anything: per alert, pages, firing episodes, off-hours
share, time to acknowledge, whether anyone acted and how many resolved on their own. The receiver's log or the
paging tool's export and Prometheus's `ALERTS` series are better than memory; in a lab, a report from the
receiver's log matched Alertmanager's own counter but saw only the flaps that were notified, so I use what fired
as well as what paged. Then I cut, worst first: delete alerts nobody acts on, move cause alerts to tickets, damp
flapping ones, group and inhibit duplicates, and replace static thresholds with SLO burn-rate pages. I keep
incidents well under the Google SRE book's ceiling of two per 12-hour shift (it expects a median of zero), track
pages and incidents per shift weekly at handover, and require an owner, a runbook, a review and an estimate of
pager-budget use for every new paging rule. And I check the rotation itself: enough people, follow-the-sun where
possible, a secondary with an escalation timeout, time off or compensation after a bad night.

**Follow-up chain.**

1. *Which alert do you fix first?* The one with the most pages and the least action.
2. *Product says every alert is important.* Then each needs an owner and a runbook; the ones nobody acts on
   become tickets, and we watch whether anything was missed.

**Weak answer and red flags.** "Hire more people." "Raise every threshold." Changing alerts without measuring.

**Chapter:** [G10](../07-observability-sre/10-alert-design-on-call.md#measuring-the-load-measured-then-practice).

</details>

### IM-03 A shared database failed and every service paged. How do you design the alerting so one outage is one page?

`SRE, Platform · senior · alerting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Grouping, inhibition and symptom-based paging working together.

**Strong spoken answer.** Three things. Page on the user-facing symptom at one level of the stack, not on every
layer's errors; lower layers open tickets. Group so that one problem is one notification: in a lab, fifty
instance alerts were one notification grouped by alert name and service, and fifty grouped by instance. And
inhibit dependants: while the database's alert fires, an inhibit rule with the right `equal` labels mutes the
alerts of services that depend on it; in the lab a service-level page muted all fifty instance tickets, which
Alertmanager still listed as suppressed. The sharp edges: source and target matchers must be disjoint (an alert
that matches both sides cannot be inhibited by alerts that also match both, so use `alertname="DatabaseDown"`
against `severity="page", alertname!="DatabaseDown"`); `equal` labels missing on both sides count as equal, so a
missing label mutes everything; the source must be firing when the targets' group is sent; and muted alerts must
stay visible to the responder.

**Follow-up chain.**

1. *How do you know which services depend on the database?* A label on the alerts (dependency, cluster), kept
   by the teams; otherwise inhibition cannot express it.
2. *Why not a silence?* A silence is a person's time-boxed decision; this relationship is permanent.

**Weak answer and red flags.** "Turn off the other alerts." Grouping by instance.

**Chapter:** [G10](../07-observability-sre/10-alert-design-on-call.md#inhibition-and-silences-measured).

</details>

### IM-04 How do you know your alerting itself works?

`SRE, Platform · staff · alerting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Monitoring the monitoring, and the time a failure goes unnoticed.

**Strong spoken answer.** A quiet pager looks the same as a broken one, so the path needs its own checks. An
always-firing Watchdog alert goes through the whole path to an external service, outside our cluster and
provider, that pages when the notifications stop. The delay matters: Prometheus gives each alert an end time
4 x max(evaluation interval, resend delay) ahead, 4 minutes by default, so in a lab, after Prometheus was
stopped, Alertmanager kept sending the Watchdog and resolved it only 205 to 206 seconds after the stop. The
external check learns of the failure at the last notification plus its own threshold, so the threshold is the
detection time I choose. Beyond that: unit tests
for rules (`promtool test rules`), route tests (`amtool config routes test`) in CI, an alert on
`alertmanager_notifications_failed_total`, two or three Alertmanagers in a cluster, and a real test page after
every change to the configuration.

**Follow-up chain.**

1. *Who watches the external service?* Its own redundancy, and a person noticing the absence of the daily test
   page; at some point you accept the risk.
2. *Prometheus is up but the rule is broken?* Unit tests and the `ALERTS` series; a Watchdog only proves the path.

**Weak answer and red flags.** "We would notice." A dead man's switch inside the same cluster.

**Chapter:** [G10](../07-observability-sre/10-alert-design-on-call.md#when-the-alerting-path-itself-dies-measured).

</details>

### IM-05 You are the incident commander for a major outage. What do you do in the first ten minutes?

`SRE, Platform · senior · incident command`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Taking command without taking over the keyboard.

**Strong spoken answer.** I say in the channel that I am the incident commander, so there is one point of
coordination, and open the living incident document, which the SRE book calls the commander's most important
responsibility. I get the current picture in a minute: what users see, since when,
how bad (the SLI and the alert), and what changed recently. I set a severity, choosing the higher one when unsure,
and assign roles: who changes the system (operations, with the subject matter experts), who sends updates and when
the first one goes out, who keeps the timeline. Then I agree the first mitigation with operations, the fastest safe
and reversible step that matches the evidence, give it to a named person with a time box, and ask how we will know
it worked; if there are two people, one acts while the other reads the errors and the change log. I do not debug myself. Every few minutes I restate the state and the next step, and I decide when people
disagree after asking for strong objections.

**Follow-up chain.**

1. *A director joins and starts asking questions in the channel.* The communications lead takes them to a
   stakeholder channel with a scheduled update.
2. *It drags on for hours.* The planning role arranges handoffs; I hand command over explicitly and announce it.

**Weak answer and red flags.** "I would start looking at the logs." No roles, no updates, no verification.

**Chapter:** [G11](../07-observability-sre/11-incident-command-postmortems.md#roles-who-does-what-documentation).

</details>

### IM-06 During an outage, do you mitigate first or find the root cause first?

`SRE, Platform, DevOps · fundamental · incident response`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Priorities, and that mitigation is verified, not assumed.

**Strong spoken answer.** Mitigate first: roll back, turn off a feature, shift traffic or add capacity, whatever
restores users fastest and can be undone, and keep the evidence for later; the Google SRE workbook puts it as
stopping the impact first and then finding the root cause. But a mitigation is a hypothesis. In a lab drill, a
dependency started failing 40 seconds after an unrelated deploy; the runbook rolled the deploy back, the 10-second
error ratio did not move, and only turning off the feature that used the dependency stopped the errors. A wrong
step costs the whole verification window at the outage's error rate, and reading the evidence first costs the
reading time at the same rate, so reading first pays only when it is quick; with two people, one acts and one
reads. Root cause comes first when mitigation keeps failing or the problem keeps coming back, when there is no safe
mitigation, or when a wrong one could make things worse, as with data corruption.

**Follow-up chain.**

1. *How long do you wait to verify?* About as long as the SLI takes to show a working fix, plus a margin: in the
   drill a working rollback showed in the 10-second ratio after about eight seconds, and the responder waited 20.
2. *The rollback is not possible.* Roll forward or turn off the code path; plan reversibility before deploying.

**Weak answer and red flags.** "Root cause first, otherwise it will come back." "We rolled back, so it is fixed."

**Chapter:** [G11](../07-observability-sre/11-incident-command-postmortems.md#mitigate-first-and-verify-measured-with-the-costs-computed).

</details>

### IM-07 What makes a good postmortem, and how do you make sure its action items get done?

`SRE, Platform · senior · postmortems`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Blameless learning that changes the system.

**Strong spoken answer.** It is blameless: it looks for the conditions in the system that let ordinary actions cause
harm, and assumes people acted sensibly on what they knew, because otherwise people hide the facts that explain the
outage. It states counted impact with its source, a timeline from the records (change log, alerts, chat), how the
problem was detected and mitigated, several contributing factors and the trigger rather than one root cause, what
went well, what went badly and where we got lucky. Its action items are specific, typed (prevent, mitigate,
detect), prioritised, owned by one person, tracked in the normal backlog with a due date, and include prevention,
not only faster response. Follow-through: a regular review of open items, completion tracked as a metric, and
postmortems shared beyond the team so the same factor is fixed elsewhere.

**Follow-up chain.**

1. *A team keeps writing "human error" as the root cause.* Ask what made the error possible and harmful, and
   make the action item change that.
2. *Action items never get prioritised.* Tie them to the error-budget policy: when the budget is spent,
   reliability work comes first.

**Weak answer and red flags.** "We find who caused it." Action items like "be more careful" or "improve
monitoring".

**Chapter:** [G11](../07-observability-sre/11-incident-command-postmortems.md#postmortems-that-change-something-documentation-and-practice).

</details>

### IM-08 Tell me about a significant incident you were part of. (behavioural)

`SRE, Platform, DevOps · senior · behavioural`

<details markdown="1"><summary>How to prepare (a template, not an answer)</summary>

**What is being tested.** Whether you have handled incidents, how you behave under pressure, and whether you
learn without blaming.

**This handbook does not supply an answer**, because an invented story fails the first follow-up question. Prepare
one real incident, checked against its postmortem or your notes, in this shape:

- **Situation:** the service, what users saw, how many and for how long (counted, with the source).
- **Task:** your role (on-call, incident commander, subject matter expert, communications).
- **Actions:** how it was detected; the first mitigation, how you verified it, what did not work and how you
  noticed; how you coordinated, communicated and handed over.
- **Result:** time to mitigate, impact, and the action items you owned and whether they were done.
- **Reflection:** one thing you would do differently, without blaming anyone.

**Follow-up chain to rehearse.** *What would you have done with half the information?* *Who disagreed with you,
and how was it resolved?* *What did the postmortem change, and how do you know?*

**Weak answer and red flags.** A hero story with no team, a story that blames a colleague, numbers you cannot back
up. If you have not handled one, say so and describe a drill or game day, and say that it was one.

**Chapter:** [G11](../07-observability-sre/11-incident-command-postmortems.md#behavioural-tell-me-about-an-incident-you-handled-a-template-not-an-answer).

</details>

### IM-09 We run two Alertmanagers for redundancy. What can go wrong?

`SRE · senior · alerting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Alertmanager high availability in practice.

**Strong spoken answer.** Two misconfigurations, both measured in a lab with an alert repeating every 10 seconds. If
the two are not clustered, each notifies independently and every page arrives twice: 10 to 12 notifications a minute
against 4 for a clustered pair. If Prometheus sends to only one of them, for example through a load balancer, stopping
that one silences the alert. Its clustered peer was running but had never received the alert, so it sent nothing. The
documented setup is a cluster with every Prometheus sending every alert to every member. In the lab that pair sent
each notification once and carried on from the survivor when a member stopped. Add a dead man's switch watched from
outside, because the alerting path's own death is silent.

**Follow-up chain.**

1. *How do you check?* `/api/v2/status` on each member: cluster status and peers.
2. *Ports?* The README says the cluster port needs both TCP and UDP.

**Weak answer and red flags.** "Two instances behind a load balancer." "Duplicates are harmless."

**Chapter:** [K10](../11-system-design/10-incident-response-system.md#deep-dive-1-making-the-notification-path-redundant-measured).

</details>
