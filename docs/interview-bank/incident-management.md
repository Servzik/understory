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
Alertmanager walks its routing tree (the first matching child wins), puts the alert in a group by the route's
`group_by` labels, checks inhibit rules and silences, and the group's timers decide when to send: group_wait for
the first notification, group_interval for changes, repeat_interval for an unchanged group. The receiver, often
a paging tool, handles schedules, acknowledgement and escalation. In a lab with short timers, fifty instance
alerts became one notification after about 9 seconds when grouped by service. Each stage adds delay:
evaluation, `for`, group_wait, and for an alert joining an open group, up to a whole group_interval.

**Follow-up chain.**

1. *Where would you look if a page came ten minutes late?* `for`, the evaluation interval, group_wait and
   group_interval on that route, and the alert's `activeAt` against the notification time.
2. *What if two Alertmanagers run?* Prometheus sends to both; they gossip the notification log and silences so
   one notification goes out.

**Weak answer and red flags.** "Prometheus sends the page." Not knowing grouping or the timers.

**Chapter:** [G10](../07-observability-sre/10-alert-design-on-call.md#the-three-timers-measured).

</details>

### IM-02 Our on-call gets 40 pages a week and people are leaving the rotation. What do you do?

`SRE, Platform · senior · on-call`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Treating pager load as an engineering problem with data.

**Strong spoken answer.** I measure before changing anything: per alert, pages, firing episodes, off-hours
share, time to acknowledge, whether anyone acted and how many resolved on their own. The receiver's log or the
paging tool's export is enough; in a lab, that report singled out a flapping alert whose every episode ended
within a minute, before anyone could act. Then I cut, worst first: delete alerts nobody acts on, move cause
alerts to tickets, damp flapping ones, group and inhibit duplicates, and replace static thresholds with SLO
burn-rate pages. I set a target, such as the Google SRE book's two incidents per 12-hour shift, track pages per
shift weekly at handover, and require an owner, a runbook and a review for every new paging rule. And I check
the rotation itself: enough people, a secondary, time off after a bad night.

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
inhibit dependants: while the database's page fires, an inhibit rule with the right `equal` labels mutes the
pages or tickets of services that depend on it; in the lab a service-level page muted all fifty instance
tickets, which Alertmanager still listed as suppressed. The risks are wrong `equal` labels, which let one page
mute unrelated alerts, and hiding information, so muted alerts must stay visible to the responder.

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
four times the resend delay ahead, so in a lab, after Prometheus was stopped, Alertmanager kept sending the
Watchdog and resolved it only 207 seconds after the stop. The external check must
therefore alert on missing notifications after a few minutes, not wait for a "resolved". Beyond that: unit tests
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
