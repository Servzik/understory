# G10 Alert design and on-call health

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-11-24
**Prerequisites:** [G1](01-slis-slos-error-budgets.md) and [G2](02-burn-rate-alerting.md) (what to page on:
SLO burn rates); [G3](03-prometheus-internals.md) for how Prometheus evaluates rules. Incidents themselves are
G11.

**Progress**

- [ ] I can say what makes an alert worth paging for, and what goes to a ticket or a dashboard instead
- [ ] I can trace an alert from a rule through Alertmanager's routing, grouping, timers, inhibition and silences
- [ ] I can predict how many notifications a burst of alerts, a flapping condition or a dead Prometheus produces
- [ ] I can measure the load on an on-call rotation and say which alerts to fix or delete first
- [ ] I can prove the alerting path itself works, and say how long a failure goes unnoticed
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Every page interrupts a person, often at night, and a rotation that pages too often stops reading pages: the
real outage arrives as one more notification among hundreds. Alert design is therefore an engineering problem
with two sides. One is deciding what deserves a human (a user-visible symptom that needs judgement now); the
other is the machinery between a rule and a phone, where one outage can become fifty pages or none at all.
Interviewers ask "what makes an alert good?", "how do you fix a noisy rotation?" and "page or ticket?". The lab
runs Prometheus and Alertmanager against a receiver that records every notification, and measures grouping, the
three timers, inhibition, a silence, a flapping condition with and without `for` and `keep_firing_for`, what
happens to an always-firing Watchdog when Prometheus dies, and a per-alert load report.

## Mental model

```text
 rule        expr + for (pending first) + keep_firing_for (hold after it clears) + labels (severity, team)
             Prometheus evaluates it every evaluation_interval and sends firing alerts to every Alertmanager,
             again at most every resend delay (1m), each with an end time 4 x max(interval, resend delay) ahead
 Alertmanager
   route     a tree of matchers; the first matching child wins unless continue: true; each route names a receiver
   group     alerts with the same group_by values form one group = one notification thread
   timers    group_wait (first notification), group_interval (changes to a group), repeat_interval (nothing changed)
   inhibit   a source alert (a page) mutes target alerts (its tickets) with equal labels
   silence   a time-boxed mute by matchers, made by a person
   notify    sent only when something changed or repeat_interval passed; resolved alerts sent per receiver setting
 the human   page = urgent + actionable + user-visible; ticket = act this week; dashboard = look when asked
 health      pages per shift, off-hours pages, share acted on, repeats, self-resolving; dead man's switch outside
```

## How it actually works

### The lab

The lab script ([lab page](../labs/slo-burn-rate.md), `run-g10.sh` in `labs/14-slo-burn-rate`) runs
Prometheus v3.16.0 (scrape and rule evaluation every 2 s), Alertmanager v0.35.0 and a small webhook receiver
(`alerting/hook.py`, which keeps every notification and serves them as JSON lines) on a Docker network, with the
G3 exporter as the source of series it can switch on and off. The rules: `InstanceProblem`, one ticket per
instance (50 when the exporter serves 50 series); `ServiceDown`, a page for the whole service; three copies of a
flapping condition (no `for`, `for: 10s`, `keep_firing_for: 30s`); and `Watchdog`, which is always firing. The
Alertmanager configuration uses short timers so that the lab finishes (group_wait 5s, group_interval 10s,
repeat_interval 1m; 1s, 5s and 10s on the Watchdog route) and routes Watchdog, the flapping service, pages and
tickets to four receiver paths. Figures are from run 4 (8 of 8 checks passed in each);
runs 1 to 3 were of earlier versions (the lab page lists what they taught).

### Routing: one receiver per alert, the first match wins (measured)

The routing tree is matched top-down: a child route that matches takes the alert, and its siblings are not tried
unless it sets `continue: true` (documentation). `amtool config routes test` shows where a label set would go
without sending anything. In the lab, `ServiceDown` (severity page) went to `page`, `InstanceProblem` to the
default `ticket`, and `Flappy`, which also carries `severity=page`, went to `flap`, because the `service="flap"`
route comes before the `severity="page"` route. Route order is policy; test it like code.

### Grouping: fifty alerts, one notification (measured)

Fifty instances failing at once are one problem. With `group_by: [alertname, service]`, Alertmanager sent **one**
notification carrying all 50 firing alerts, the first 9 s after the series appeared (rule
evaluation, the first send from Prometheus, then group_wait), and when the series went away, one notification
with 50 resolved alerts. With `group_by: [alertname, id]`, one group per instance, the same event produced **50**
notifications. Grouping is the single biggest lever on notification volume. Group by what one person fixes
together (alert name, service, cluster), never by an instance or a request ID; `group_by: ['...']` turns
grouping off entirely (documentation).

### The three timers (measured)

Each group runs its own clock. The defaults, from Alertmanager's source, are group_wait 30 s, group_interval
5 min and repeat_interval 4 h. In the lab (5 s, 10 s, 1 min), 10 alerts arrived at t = 0 and 40 more at t = 9 s:

| Notification | At (s) | Firing alerts | Why |
|---|---|---|---|
| First | 8 | 10 | group_wait: wait for the rest of the group before the first page |
| Second | 18 | 50 | the 40 new alerts waited for the next group_interval tick |
| Third | 88 | 50 | nothing changed for repeat_interval, checked at the next tick |

The mechanism, from the source: at every group_interval tick Alertmanager compares the group with what it last
sent to that receiver, and notifies only for a first notification, new firing alerts, all alerts resolved, new
resolved alerts (if the receiver sends resolved notifications) or an elapsed repeat_interval. So a change to a
group can wait up to group_interval, and a repeat comes on the first tick after repeat_interval has passed. A
group that is created for an alert already older than group_wait is flushed at once. The trade-off is plain:
a long group_wait or group_interval means fewer, fuller notifications and later pages; for pages, the
default 30 s and 5 min are a common starting point, and a 4 h repeat_interval re-pages an open incident a few
times a night.

### Inhibition and silences (measured)

With 150 series, `ServiceDown` (a page) fired, and the inhibit rule (source `severity="page"`, target
`severity="ticket"`, `equal: [service]`) muted all 50 `InstanceProblem` tickets: one page, no tickets, and
Alertmanager's API listed the 50 alerts as `suppressed`, each with `inhibitedBy` set. A silence on
`alertname=InstanceProblem`, made through the API with an end time and a comment, did the same for a different
reason: 50 alerts held, all `suppressed` with `silencedBy`, and no notification. Both keep alerts in
Alertmanager, so the API and UI still show them; neither stops Prometheus from evaluating the rule. The difference
is who decides: an inhibit rule is permanent configuration that encodes "the page already covers this"; a
silence is a person's decision for a maintenance window or a known issue, and it should always expire. An
inhibit rule's `equal` labels matter: without `service` there, any page anywhere would mute every ticket.

### Flapping: `for` and `keep_firing_for` (measured)

The same condition was true for 6 s out of every 12 s, five times, on three rules routed with `group_by:
[alertname]`:

| Rule | Firing notifications | Resolved notifications |
|---|---|---|
| no `for` | 5 | 5 |
| `for: 10s` | 0 | 0 |
| `keep_firing_for: 30s` | 2 | 1 |

Without `for`, every flap was a new alert (a new start time) and a new page, followed by a "resolved". `for:
10s` keeps an alert pending until the condition has held for 10 s, so it never fired: right for a blip, but the
same rule would also stay silent through a real problem that flaps faster than `for`. `keep_firing_for: 30s`
keeps a firing alert firing for 30 s after the condition clears (Prometheus resets the hold when the condition
comes back), so the five flaps became one alert that resolved once, 30 s after the last one; its second firing
notification was the repeat, because the alert outlived the 1 min repeat_interval. Note that Alertmanager's own
group_interval also damps flapping: the lab's 10 s is short on purpose, and at the default 5 min several of these
flaps would have fallen between two ticks.

### When the alerting path itself dies (measured)

An alerting system that is down sends nothing, which looks exactly like a quiet night. The standard defence is a
dead man's switch: an alert that always fires (`expr: vector(1)`), routed to something outside the alerting stack
that pages when the notifications stop. The lab's Watchdog notified every 15 s while Prometheus ran
(2 in 30 s: repeat_interval 10s, checked on 5 s ticks). Then Prometheus was stopped:

- Alertmanager kept sending firing Watchdog notifications (13 more, the last 192 s after the stop);
- it resolved the alert 207 s after the stop.

The reason is in Prometheus's source: each time it sends an alert it sets the alert's end time to four times
the larger of the evaluation interval and the resend delay (1 min by default) ahead, to survive two missed
sends; Alertmanager treats the alert as firing until that time passes. The last send came up to a minute before
the stop, so the alert lived 3 to 4 min after it. A dead Prometheus is invisible to Alertmanager for that long, and to a receiver that only watches for "resolved" for longer. The external check
must alert on missing notifications (no Watchdog for a few minutes), and it must run outside the cluster,
network and provider that it watches. A dead Alertmanager is caught the same way, and a second Prometheus can
alert on the first (`up` of the other server).

### Measuring the load (measured, then practice)

Notification volume is measurable, and the receiver's log is enough to start. For each receiver and alert the
lab counted notifications, firing episodes (distinct start times per alert), resolved episodes, and how many
resolved in under a minute:

| Receiver | Alert | Notifications | Episodes | Resolved | Resolved in < 60 s | Median length (s) |
|---|---|---|---|---|---|---|
| `deadman` | `Watchdog` | 50 | 1 | 1 | 0 | 736 |
| `flap` | `Flappy` | 10 | 5 | 5 | 5 | 8 |
| `flap` | `FlappyKeep` | 3 | 1 | 1 | 0 | 104 |
| `page` | `ServiceDown` | 2 | 1 | 1 | 1 | 34 |
| `ticket` | `InstanceProblem` | 106 | 150 | 150 | 100 | 28 |

Most rows are the lab's own doing: it switches series on and off for each section, so `InstanceProblem` had
150 short episodes, and `Watchdog` one long one. That is what such a report is for: it shows what each alert
cost, and a person decides which are noise. The receiver recorded 171 notifications, the same number as Alertmanager's own
`alertmanager_notifications_total{integration="webhook"}`, with no failures. The row that stands out is
`Flappy`: 5 episodes, every one resolved within a minute, before anyone could have acted. In production
the same report, run weekly over the paging receiver, is the start of an on-call review.

What to measure in a real rotation (practice; the Google SRE books give the reference points):

- **Pages per shift.** The SRE book's limit is two incidents per 12-hour shift, derived from its estimate that
  handling one (diagnosis, mitigation, postmortem, fixes) takes about six hours; its workbook describes a team
  with a budget of two pages per shift that was getting five (documentation).
- **Time on call.** The same book caps on-call at 25% of an SRE's time, which gives at least eight engineers for a
  single-site 24/7 rotation with a primary and a secondary, or six per site for two sites (documentation).
- **Share of pages acted on, and how.** A page with no action, or with a rote action, is a candidate for deletion
  or automation. Self-resolving pages (as in the table) are the first to look at.
- **Repeats and duplicates.** The same alert night after night, or two pages for one problem.
- **Off-hours pages and time to acknowledge.** The cost to people, and whether the rotation is still responsive.

Response time is part of the design: the SRE book gives 5 minutes for user-facing or time-critical services and
30 minutes for less time-sensitive ones as typical (documentation), and a 5-minute response decides where the
on-call engineer can be.

### What makes an alert good (documentation and practice)

The SRE book's test for a paging rule asks whether it detects something urgent, actionable and user-visible that
nothing else detects, and states the principle in one line: "Every page should be actionable." (Google SRE book,
chapter 6). Prometheus's own guidance summarises the same idea: alert on symptoms close to the user, keep
alerting simple, link to dashboards that show the cause, and avoid pages that require no action (documentation).
In practice:

- **Page on symptoms, investigate causes.** Error rate and latency where users see them, or an SLO burn rate
  (G2); a full disk, a dead pod or a high CPU are causes, which go to tickets or dashboards unless they will
  certainly hurt users soon (a disk filling in four hours is worth a page; one at 85% is not).
- **Two severities.** Page (a person now) and ticket (working hours). A third level that nobody reads is noise.
- **Every alert carries its context.** A summary, the service and team, the current value, a dashboard link and
  a runbook link, in annotations; the runbook says what to check first and how to mitigate.
- **Every alert has an owner** (a `team` label routed to that team), and a page that nobody owns is deleted.
- **Test rules and routes.** `promtool test rules` for the expressions (G2), `amtool config routes test` for
  the routing, and a dead man's switch for the path end to end.

## Hands-on

```bash
bash labs/14-slo-burn-rate/run-g10.sh          # about 14 minutes; needs Docker, Python and the G3 exporter image (run-g3.sh once)
KEEP=1 bash labs/14-slo-burn-rate/run-g10.sh   # keep Prometheus on 127.0.0.1:9099, Alertmanager on :19093, the receiver on :19000
```

What the lab used:

```text
Prometheus: evaluation_interval 2s; alerting.alertmanagers; rules with for, keep_firing_for, labels
Alertmanager: route (group_by, group_wait, group_interval, repeat_interval, matchers), inhibit_rules, receivers
GET /api/v2/alerts?filter=alertname="..."  (status.state, inhibitedBy, silencedBy)
POST /api/v2/silences, DELETE /api/v2/silence/{id}, POST /-/reload, GET /metrics
amtool check-config, amtool config routes test
```

```yaml
route:
  receiver: ticket
  group_by: [alertname, service]
  group_wait: 5s           # lab values; the defaults are 30s, 5m, 4h
  group_interval: 10s
  repeat_interval: 1m
  routes:
    - matchers: ['alertname="Watchdog"']
      receiver: deadman
      repeat_interval: 10s
    - matchers: ['service="flap"']
      receiver: flap
    - matchers: ['severity="page"']
      receiver: page
inhibit_rules:
  - source_matchers: ['severity="page"']
    target_matchers: ['severity="ticket"']
    equal: [service]
```

Break-it exercises (predict first):

1. Remove `equal: [service]` from the inhibit rule and fire a page for another service. What happens to the
   tickets of `demo`?
2. Move the `severity="page"` route above the `service="flap"` route. Where do the flapping alerts go now, and
   what does `amtool config routes test` say?
3. Set group_interval to 1 min on the flap route and rerun section 5. How many notifications does `Flappy`
   produce?
4. Set `--rules.alert.resend-delay=10s` on Prometheus and rerun section 6. How long does the Watchdog survive
   the stop now?
5. Add `for: 10s` and `keep_firing_for: 30s` to the same rule. Does it fire for the 6-second flaps?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| One outage, dozens of pages | `group_by` too fine (instance, pod) or no inhibition of cause alerts | Notifications per group; alert labels | Group by service and alert; inhibit tickets by the page; page on the symptom only |
| Page arrives minutes after the problem | `for`, evaluation interval, group_wait, a long group_interval for added alerts | Alert `activeAt` versus notification time | Shorter `for` on fast-burn pages; review timers per route |
| The same incident re-pages all night | repeat_interval shorter than the time to fix | Notification log | Longer repeat_interval for acknowledged incidents; acknowledgement in the paging tool |
| Pages that resolve themselves | Threshold at the noise level; no `for` or `keep_firing_for` | Load report: episodes under a minute | Raise or smooth the threshold; burn rates over windows; delete if nobody acts |
| Alerts go to the wrong team | Route order, a missing `continue`, a missing `team` label | `amtool config routes test` | Route tests in CI; required labels in rule review |
| Alerts visible in Alertmanager but nobody notified | Silenced or inhibited; a forgotten silence | `/api/v2/alerts` state, `silencedBy`, `inhibitedBy` | Silences with short end times and comments; review active silences |
| Nothing pages during a real outage | Prometheus or Alertmanager down, network, a broken receiver | No Watchdog notifications; `alertmanager_notifications_failed_total` | External dead man's switch; alert on notification failures; Alertmanager HA |
| An alert never fires | `for` longer than the condition lasts; rule never matches (labels, staleness) | Rule state in the Prometheus UI, `ALERTS` series | Unit tests with `promtool`; shorter `for` or `keep_firing_for` |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Coarse `group_by` | Fewer, fuller notifications | One notification can hide a second, unrelated problem in the same group |
| Long group_wait / group_interval | Complete first notifications; inhibition has time to apply | Later pages; changes to an open group arrive late |
| `for` | Blips never page | Delay on every real page; misses fast-flapping problems |
| `keep_firing_for` | One alert per flapping problem | Alerts outlive the problem; resolved notifications come late |
| Symptom-only paging | Few, meaningful pages | Causes found later, by people with dashboards |
| Burn-rate pages (G2) | Pages tied to user impact and budget | Need an SLO and enough traffic |
| Alertmanager | Open, label-driven, testable, HA by gossip | Routing in YAML; paging, escalation and schedules need another tool |
| Grafana alerting or a vendor | Alert rules next to dashboards, schedules and escalation built in | Another place where alert logic lives; tool lock-in |

## Production concerns

- **High availability.** Run two or three Alertmanagers as a cluster (gossip on `--cluster.*` flags), and have
  every Prometheus send to all of them; the cluster shares silences and the notification log so that one
  notification goes out (documentation). Do not load-balance Prometheus's alerts across them.
- **Escalation and schedules.** Alertmanager sends; a paging tool (PagerDuty, Opsgenie, Grafana OnCall and the
  like) handles schedules, acknowledgement and escalation to a secondary. Test escalation on purpose.
- **Ownership.** Every rule has a `team` label and a runbook; routes are per team; a page without an owner is
  deleted. Review new paging rules like code.
- **Alert reviews.** Weekly, the on-call hands over with the load report: which pages, which were acted on,
  which to fix, tune or delete. Track pages per shift as a metric of its own.
- **Maintenance.** Silences for planned work with an end time and a comment; `time_intervals` with
  `mute_time_intervals` for recurring windows (documentation).
- **People.** A sustainable rotation has enough people (the SRE book's eight for one site), a handover, time
  off after a bad night and a cap on pages; these are design decisions, not perks.
- **The path itself.** External dead man's switch, an alert on `alertmanager_notifications_failed_total`, and a
  test page through the real receiver after every change to the configuration.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "More alerts mean better coverage." | More pages mean slower response to the one that matters; alert on symptoms, investigate causes. |
| "`for: 5m` makes an alert reliable." | It delays every page by 5 min and still misses a problem that flaps faster than 5 min; `keep_firing_for` is for flapping. |
| "Alertmanager sends each alert once." | It sends per group, again for changes and after repeat_interval; the lab's 50 alerts were one notification or 50. |
| "When Prometheus dies, its alerts resolve." | They stay firing in Alertmanager until their end time, 3 to 4 min with the default resend delay. |
| "Silences and inhibition delete alerts." | Both only mute notifications; the alerts stay in Alertmanager and the API. |
| "A quiet pager means a healthy system." | It can mean a dead alerting path; only an external dead man's switch can tell the difference. |
| "On-call pain is a people problem." | Pager load is measurable and mostly comes from alert design; fix the alerts first. |

## Interview section

### Say it out loud (about 60 seconds)

> A good page is urgent, actionable and visible to users, so I page on symptoms such as error rate, latency or an
> SLO burn rate, and send causes like a full disk or a dead pod to tickets and dashboards. Between the rule and
> the phone is Alertmanager: a routing tree where the first match wins, grouping, three timers, inhibition and
> silences. In a lab, fifty failing instances became one notification grouped by service and fifty grouped by
> instance; the first page waited group_wait, added alerts waited for group_interval, and an unchanged group
> repeated after repeat_interval. A service-level page inhibited all fifty instance tickets. A flapping condition
> paged on every flap without `for`, never with `for: 10s`, and once with `keep_firing_for`. And when Prometheus
> died, Alertmanager kept the always-firing Watchdog alive for three to four minutes, so the dead man's switch must
> watch for missing notifications from outside. For on-call health I measure pages per shift, the share acted
> on and self-resolving pages, and delete or fix alerts until the load is about two incidents a shift.

### Fundamental

**Q1. What makes an alert good, and what should page rather than open a ticket?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Symptom versus cause, and urgency.

**Strong answer.** A page should mean a person must act now: something users feel or will feel soon, that needs
judgement, and that nothing else is already paging for. That points to symptoms near the user (error rate,
latency, an SLO burning its budget fast) rather than causes (CPU, one pod, a disk at 85%), which go to tickets
or dashboards unless they will certainly hurt users soon. Every page carries a summary, the current value, a
dashboard and a runbook, and has an owning team. A ticket is for something that needs action within days; the
rest is a dashboard. The Google SRE book's rule is that every page should be actionable; a page with no action
or a rote one is deleted or automated.

**Follow-ups.** *A disk filling up?* Page on the predicted time to full if it is hours away; ticket otherwise.
*How many severities?* Two: page and ticket.

</details>

**Q2. What do group_wait, group_interval and repeat_interval do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Alertmanager's timing, from which notification latency and volume follow.

**Strong answer.** Alerts are grouped by `group_by`, and each group has its own timers. group_wait (30 s by
default) delays the first notification so that related alerts and inhibiting alerts can arrive; group_interval
(5 min) is the tick at which changes to the group (new or resolved alerts) are sent; repeat_interval (4 h) resends
an unchanged group. In a lab with 5 s, 10 s and 1 min, 10 alerts were sent at 8 s, 40 added ones at
18 s on the next tick, and the unchanged group again at 88 s. So a new alert in an open group can wait a
whole group_interval, which matters for pages.

**Follow-ups.** *Why not group_wait 0?* The first page would carry one alert of fifty and inhibition might not
have applied yet. *What resets the repeat?* Any change to the group's firing set.

</details>

### Senior

**Q3. An alert flaps and pages ten times a night. What do you do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** `for`, `keep_firing_for`, Alertmanager damping, and whether the alert should exist.

**Strong answer.** First, whether it should page at all: if it resolves itself before anyone can act, it is not
actionable, and the threshold sits in the noise. If the signal is right, I damp it. `for` makes the condition
hold for a time before firing, which removes blips but delays every page and never fires for a problem that
flaps faster than `for`; `keep_firing_for` holds a firing alert for a time after it clears, so a flapping
problem becomes one alert. In a lab where a condition was true 6 s in every 12 s, no `for` gave 5 pages,
`for: 10s` none, and `keep_firing_for: 30s` one alert that resolved once. Better still, alert on a rate or a burn
rate over a window, which is smooth by construction, and let Alertmanager's group_interval absorb the rest.

**Follow-ups.** *Downside of `keep_firing_for`?* The resolved notification comes late, and an alert can outlive
the problem. *Both together?* Yes: `for` against blips, `keep_firing_for` against gaps.

</details>

**Q4. A database outage produced a page from every service that uses it. How do you design that away?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Grouping, inhibition and routing as a design.

**Strong answer.** Three tools. Group by service and alert name, so each service sends one notification, not one
per instance: in a lab, fifty instance alerts were one notification grouped by service and fifty grouped by
instance. Inhibit dependants: when the database's own page fires, an inhibit rule mutes the symptom pages or
tickets that carry the same `equal` labels (cluster, dependency); in the lab a service page muted all fifty
instance tickets, and Alertmanager still listed them as suppressed. And page only on the user-facing symptom at
one level of the stack, so lower layers ticket. The care points: `equal` labels must be right, or one page mutes
unrelated alerts; and inhibition hides information, so the muted alerts must stay visible in the UI.

**Follow-ups.** *Inhibition versus silence?* Configuration for a known relationship versus a person's
time-boxed decision. *What if the source alert is flapping?* The targets flap with it; damp the source.

</details>

### Staff

**Q5. You take over a rotation that gets 40 pages a week and people are leaving it. What is your plan?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Measuring pager load, prioritising fixes, and the human side.

**Strong answer.** Measure first: for a month of pages, per alert, the count, episodes, off-hours share, time to
acknowledge, whether anyone acted, and how many resolved on their own. Then cut: delete alerts nobody acts on,
turn cause alerts into tickets, damp or reshape flapping ones, group and inhibit duplicates, and replace
threshold pages with SLO burn-rate pages where an SLO exists. Set a target, such as the SRE book's two incidents
per 12-hour shift, and track pages per shift as a metric with a weekly review at handover. Make the rotation big
enough (the same book derives eight people for one site), give time off after bad nights, and stop new paging
rules without an owner, a runbook and a review. Finally, check the path: an external dead man's switch, because a
quiet pager can also be a broken one.

**Follow-ups.** *Which alert first?* The one with the most pages and the least action. *How do you keep it
fixed?* A pager budget, alert reviews, and rule changes reviewed like code.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Page if | urgent, actionable, user-visible, needs judgement, not already paged |
| Group | `group_by: [alertname, service]` (measured: 50 alerts -> 1 notification; by instance -> 50) |
| Timers (defaults) | group_wait 30s, group_interval 5m, repeat_interval 4h |
| Routing | first matching child route wins unless `continue: true`; `amtool config routes test` |
| Inhibit | page mutes its tickets, `equal: [service]` (measured: 50 suppressed) |
| Flapping | `for` against blips; `keep_firing_for` against gaps (measured: 5 pages / 0 / 1 alert) |
| Dead Prometheus | alerts stay firing in Alertmanager 3 to 4 min (end time = last send + 4 x resend delay 1m) |
| Dead man's switch | always-firing Watchdog to an external check that pages on silence |
| Load | pages per shift (target about 2 per 12 h), share acted on, self-resolving, repeats |

## Self-check

1. Fifty pods of one service fail at once. With `group_by: [alertname, pod]`, how many notifications? With
   `[alertname, service]`?
2. An alert joins an open group 1 s after a notification. With group_interval 5 min, when is it sent?
3. Why can `for: 10m` make an alert never fire during a real problem?
4. Prometheus crashes. Why does the Watchdog keep firing in Alertmanager, and for about how long by default?
5. Name three numbers you would track for on-call health, and the one you would look at first to cut pages.

<details markdown="1"><summary>Answers</summary>

1. Fifty (one group per pod); one (one group carrying fifty alerts).
2. At the next group_interval tick, up to 5 min later (it is a change to the group).
3. If the condition clears even briefly before 10 min, the pending alert resets; a flapping problem never holds
   for 10 min.
4. Each send gives the alert an end time 4 x max(evaluation interval, resend delay) ahead; with the default 1 min
   resend delay, 4 min after the last send, which came up to a minute before the crash: 3 to 4 min.
5. Pages per shift, share acted on, self-resolving pages, off-hours pages, repeats; first the alerts with the
   most pages and the least action (self-resolving ones).

</details>

## Sources

- Alertmanager v0.35.0 configuration reference (routes, `continue`, `group_by: ['...']`, timers, inhibition
  rules, `send_resolved` per receiver, time intervals) and concepts (grouping, inhibition, silences, high
  availability). <https://prometheus.io/docs/alerting/latest/configuration/>,
  <https://prometheus.io/docs/alerting/latest/alertmanager/>
- Alertmanager source v0.35.0: default route options `dispatch/route.go`; group flush and immediate flush of old
  alerts `dispatch/dispatch.go`; when a notification is sent `notify/dedup_stage.go`.
  <https://github.com/prometheus/alertmanager/tree/v0.35.0>
- Prometheus v3.16.0: alerting rules (`for`, `keep_firing_for`)
  <https://prometheus.io/docs/prometheus/latest/configuration/alerting_rules/>; source `rules/alerting.go`
  (end time 4 x max(interval, resend delay), keep-firing logic) and `cmd/prometheus/main.go`
  (`--rules.alert.resend-delay` 1m). <https://github.com/prometheus/prometheus/tree/v3.16.0>
- Prometheus, "Alerting" best practices. <https://prometheus.io/docs/practices/alerting/>
- Rob Ewaschuk, "My Philosophy on Alerting" (linked from the Prometheus practices page).
- Google SRE book: chapter 6 "Monitoring Distributed Systems" (symptoms versus causes, questions for paging
  rules), chapter 11 "Being On-Call" (25% on-call, two incidents per 12-hour shift, six hours per incident,
  team sizes, response times). <https://sre.google/sre-book/monitoring-distributed-systems/>,
  <https://sre.google/sre-book/being-on-call/>
- Google SRE workbook: "On-Call" (pager load, a team over its pager budget) and "Alerting on SLOs".
  <https://sre.google/workbook/on-call/>, <https://sre.google/workbook/alerting-on-slos/>
- Lab: `labs/14-slo-burn-rate/run-g10.sh`, `alerting/hook.py`, run 4.
