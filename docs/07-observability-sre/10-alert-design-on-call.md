# G10 Alert design and on-call health

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-25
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
runs Prometheus and Alertmanager against a receiver that records every notification, and measures routing,
grouping, the three timers, inhibition, a silence, a flapping condition with and without `for` and
`keep_firing_for` (against Prometheus's own record), what happens to an always-firing Watchdog when Prometheus
dies, and a per-alert load report.

## Mental model

```text
 rule        expr + for (pending first) + keep_firing_for (hold after it clears) + labels (severity, team)
             Prometheus evaluates it every evaluation interval and sends firing alerts to every Alertmanager,
             again at most every resend delay (1m), each with an end time 4 x max(interval, resend delay) ahead;
             a resolved alert is sent at once, then resent for 15 min
 Alertmanager
   route     a tree of matchers; the first matching child wins unless continue: true; each route names a receiver
   group     alerts with the same group_by values form one group = one notification thread
   timers    group_wait (first notification), group_interval (the tick for changes), repeat_interval (nothing changed)
   notify    at each tick, only if something changed since the last send or repeat_interval passed
   mute      inhibit rules (a page mutes its tickets, equal labels) and silences (a person's time-boxed mute),
             applied as the group is sent; muted alerts stay visible
 the human   page = urgent + actionable + user-visible; ticket = act within days; dashboard = look when asked
 health      pages per shift, off-hours pages, share acted on, repeats, self-resolving; dead man's switch outside
```

## How it actually works

### The lab

The lab script ([lab page](../labs/slo-burn-rate.md), `run-g10.sh` in `labs/14-slo-burn-rate`) runs
Prometheus v3.16.0 (scrape and rule evaluation every 2 s), one Alertmanager v0.35.0 with clustering turned off
(`--cluster.listen-address=`), and a small webhook receiver (`alerting/hook.py`) on a Docker network, with the G3
exporter as the source of series it can switch on and off. The receiver keeps every notification with the
alerts' start and end times, serves them as JSON lines, provides the clock that every time window in the lab
uses, and drives the flapping stimulus from inside the network; `alerting/notes.py` analyses the log. The rules:
`InstanceProblem`, one ticket per instance (50 when the exporter serves 50 series); `ServiceDown`, a page for the
whole service; three copies of a flapping condition (no `for`, `for: 10s`, `keep_firing_for: 30s`); and
`Watchdog`, which is always firing. Alertmanager uses short timers so that the lab finishes (group_wait 5s,
group_interval 10s, repeat_interval 1m; 1s, 5s and 10s on the Watchdog route). Times are measured from the
alerts' `startsAt`, which Prometheus sets when the alert fires. Figures are from runs 6 and 7 (8 of
8 checks passed in each); runs 1 to 5 were of earlier versions, with a review after run 4 (the lab page lists what they taught).

### Routing: one receiver per alert, the first match wins (measured)

The routing tree is matched top-down: a child route that matches takes the alert, and its siblings are not tried
unless it sets `continue: true` (documentation). `amtool config routes test` shows where a label set would go
without sending anything. In the lab, `ServiceDown` (severity page) went to `page`, `InstanceProblem` to the
default `ticket`, and `Flappy`, which also carries `severity=page`, went to `flap`, because the `service="flap"`
route comes before the `severity="page"` route. Route order is policy; test it like code.

### Grouping: fifty alerts, one notification (measured)

Fifty instances failing at once are one problem. With `group_by: [alertname, service]`, Alertmanager sent **one**
notification carrying all 50 firing alerts, 5.0 s after their `startsAt`: exactly group_wait (from the
script's switch to the notification it was 6.5 to 7.1 s, adding the scrape, the evaluation and the send). When
the series went away, one notification carried the 50 resolved alerts. With `group_by: [alertname, id]`, one
group per instance, the same event produced **50** notifications. In practice grouping is the biggest lever on
notification volume: group by what one person fixes together (alert name, service, cluster), never by an
instance or a request ID; `group_by: ['...']` turns grouping off entirely (documentation).

### The three timers (measured)

Each group runs its own clock. The defaults, from Alertmanager's source, are group_wait 30 s, group_interval
5 min and repeat_interval 4 h. In the lab (5 s, 10 s, 1 min), 10 alerts fired, and 40 more were switched on as
soon as the first notification had arrived:

| Notification | At (s after the first alerts' `startsAt`) | Firing alerts | Why |
|---|---|---|---|
| First | 5 | 10 | group_wait |
| Second | 15 | 50 | the 40 new alerts waited for the next group_interval tick |
| Third | 75 | 50 | nothing changed; repeat_interval had passed at this tick |

The mechanism, from the source: at every group_interval tick Alertmanager compares the group with what it last
sent to that receiver, and notifies only for a first notification, new firing alerts, all alerts resolved, new
resolved alerts (if the receiver sends resolved notifications) or an elapsed repeat_interval. A change to a group
can therefore wait up to a whole group_interval. The repeat is measured from the time the last send was logged and
checked only at ticks; when repeat_interval is a multiple of group_interval, the tick lands within milliseconds of
the boundary, so the repeat comes at repeat_interval or one tick later. The lab saw both: 60 s after the
second notification here, 70 s in an earlier run, and gaps of 10 and 15 s between Watchdog notifications in the
same run (repeat 10 s, ticks 5 s). With the defaults that is 4 h or 4 h 5 min (computed). A group created for an
alert already older than group_wait is sent at once, and a resolved alert that Prometheus keeps resending (it does
so for 15 minutes) causes no new notification, because nothing changed. The trade-off: a long group_wait or
group_interval means fewer, fuller notifications and later pages; for pages, the defaults are a common starting
point.

### Inhibition and silences (measured)

With 150 series, `ServiceDown` (a page) fired, and the inhibit rule (source `severity="page"`, target
`severity="ticket"`, `equal: [service]`) muted all 50 `InstanceProblem` tickets: one page, no tickets, and
Alertmanager's API listed the 50 alerts as `suppressed` with `inhibitedBy` set and none silenced. A silence on
`alertname=InstanceProblem`, made through the API with an end time and a comment, muted the same 50 alerts for a
different reason: all `suppressed` with `silencedBy` set and none inhibited, and nothing was sent, neither firing
nor resolved (the lab let the alerts resolve before it removed the silence). Both keep alerts in Alertmanager, so
the API and UI still show them; neither stops Prometheus from evaluating the rule. The difference is who decides:
an inhibit rule is permanent configuration that encodes "the page already covers this"; a silence is a person's
decision for a maintenance window or a known issue, and it should always expire.

The semantics that bite (documentation): `equal` labels that are missing on both sides count as equal, so without
`service` in `equal` any page anywhere would mute every ticket; an alert that matches both the source and the
target side cannot be inhibited by alerts that also match both, so "pages mute pages" needs disjoint matchers (a
source `alertname="DatabaseDown"`, targets `severity="page", alertname!="DatabaseDown"`); and inhibition is
checked when the targets' group is sent, so the source must already be firing by then (its `for` no longer than
the targets').

### Flapping: what Prometheus fired and what Alertmanager sent (measured)

The receiver container switched the same condition on for 6 s and off for 6 s, five times, under three rules
routed with `group_by: [alertname]`. Prometheus's own `ALERTS` series shows what each rule did; the receiver
shows what reached a person:

| Rule | Firing episodes in Prometheus | Firing notifications | Resolved notifications |
|---|---|---|---|
| no `for` | 5 (6 s each) | 2 | 2 |
| `for: 10s` | 0 | 0 | 0 |
| `keep_firing_for: 30s` | 1 (84 s) | 2 | 1 |

Without `for`, Prometheus fired five separate alerts, but Alertmanager does not follow every flap: it looks at the
group at each tick and sends only if the state differs from what it last sent. Ticks every 10 s against a 12 s
cycle caught the alert sometimes firing and sometimes resolved, so five flaps became a few firing and resolved
notifications, some naming a later flap than the one that opened the group. The exact count depends on the
timers (computed from the source, not measured): with the default 30 s group_wait, a flap that resolves before
the group's first send produces no notification at all, and an alert that is quiet at every tick is never seen.
`for: 10s` kept the alert pending until the condition had held for 10 s, so it never fired: right for a blip, but
the same rule would also stay silent through a real problem that flaps faster than `for`. `keep_firing_for: 30s`
kept the alert firing for 30 s after each clear (Prometheus resets the hold when the condition comes back), so
the five flaps were one alert in Prometheus, 84 s long, resolved once; its second firing notification was
the repeat.

### When the alerting path itself dies (measured)

An alerting system that is down sends nothing, which looks exactly like a quiet night. The standard defence is a
dead man's switch: an alert that always fires (`expr: vector(1)`), routed to something outside the alerting stack
that pages when the notifications stop. The lab's Watchdog notified 2 times in 30 s while Prometheus ran.
Then Prometheus was stopped:

- Alertmanager kept sending firing Watchdog notifications (17 to 19 more, the last 190 to 196 s after the stop);
- the alert's end time was 201 s after the stop, and Alertmanager sent "resolved" 205 to 206 s after the stop.

The reason is in Prometheus's source: each time it sends an alert it sets the alert's end time to four times the
larger of the evaluation interval and the resend delay (1 min by default) ahead, to survive two missed sends; the
last send came 39 s before the stop, so the alert lived about 4 min after that send. A dead Prometheus
is invisible to Alertmanager for up to 4 min, and a watcher that alerts after N minutes without a Watchdog
notification learns of it after the last firing notification plus N. The external check must therefore run
outside the cluster, network and provider it watches, and its threshold sets the detection time. A dead
Alertmanager is caught the same way, and a second Prometheus can alert on the first (`up` of the other server).
Alertmanager's `resolve_timeout` does not shorten this, because Prometheus's alerts always carry an end time.

### Measuring the load (measured, then practice)

Notification volume is measurable, and the receiver's log is enough to start. For each receiver and alert the
lab counted notifications, firing episodes (a distinct label set and start time), resolved episodes, how many
lasted under a minute, and the median length:

| Receiver | Alert | Notifications | Episodes | Resolved | Resolved in < 60 s | Median length (s) |
|---|---|---|---|---|---|---|
| `deadman` | `Watchdog` | 55 to 59 | 1 | 1 | 0 | 674 |
| `flap` | `Flappy` | 4 | 4 | 2 | 2 | 6 |
| `flap` | `FlappyKeep` | 3 | 1 | 1 | 0 | 84 |
| `page` | `ServiceDown` | 2 | 1 | 1 | 1 | 34 |
| `ticket` | `InstanceProblem` | 106 | 150 | 150 | 100 | 26 |

Most rows are the lab's own doing: it switches series on and off for each section, so most `InstanceProblem`
episodes were short (the 50 from the timers section lasted about two minutes), `ServiceDown` resolved within a
minute too, and `Watchdog` had one long episode; the flapping rows were set up on purpose. The receiver recorded
170 to 174 notifications, the same number as Alertmanager's own
`alertmanager_notifications_total{integration="webhook"}`, with no failures. The limit of such a report is what
it cannot see: it saw 4 of the 5 episodes that Prometheus fired for `Flappy`, because the others
were never notified. Prometheus's `ALERTS` and `ALERTS_FOR_STATE` series, or the paging tool's own export, are the
better source for what fired and what paged. In production, such a report, run weekly over the paging receiver,
is where an on-call review starts.

What to measure in a real rotation (practice; the Google SRE books give the reference points):

- **Pages and incidents per shift.** The SRE book treats two incidents per 12-hour shift as the maximum, not a
  target, derived from its estimate that handling one (diagnosis, mitigation, postmortem, fixes) takes about six
  hours, and it expects the number to be flat over time with a median of zero. An incident there is a set of
  related alerts with one cause, so count pages and incidents separately. Its workbook describes a hypothetical
  team with a pager budget of two paging incidents per shift that had been getting five a shift for a year
  (documentation).
- **Time on call.** The same book caps on-call at 25% of an SRE's time, which, with a primary and a secondary and
  week-long shifts, gives at least eight engineers for a single-site 24/7 rotation, or six per site for two sites
  (documentation).
- **Share of pages acted on, and how.** A page with no action, or with a rote action, is a candidate for deletion
  or automation. Self-resolving pages are the first to look at.
- **Repeats and duplicates.** The same alert night after night, or two pages for one problem.
- **Off-hours pages, time to acknowledge and time to mitigate.** The cost to people, and whether the rotation is
  still responsive.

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
  certainly hurt users soon (a disk predicted full in four hours is worth a page; one at 85% is not).
- **Two levels of urgency.** Page (a person now) and ticket (working hours); paging tools call these high and low
  urgency. A third level that nobody reads is noise.
- **Every alert carries its context.** A summary, the service and team, the current value, a dashboard link and
  a runbook link, in annotations; the runbook says what to check first and how to mitigate.
- **Every alert has an owner** (a `team` label routed to that team), and a page that nobody owns is deleted.
- **Test rules and routes.** `promtool test rules` for the expressions (G2), `amtool config routes test` for
  the routing, and a dead man's switch for the path end to end.

## Hands-on

```bash
bash labs/14-slo-burn-rate/run-g10.sh          # about 12 minutes; needs Docker, curl, Python and the G3 exporter image (run-g3.sh once)
KEEP=1 bash labs/14-slo-burn-rate/run-g10.sh   # keep Alertmanager on 127.0.0.1:19093 and the receiver on :19000; Prometheus is stopped by section 6 (docker start g10-prom)
```

What the lab used:

```text
Prometheus: evaluation_interval 2s; alerting.alertmanagers; rules with for, keep_firing_for, labels;
            GET /api/v1/query_range on ALERTS{alertname="...",alertstate="firing"}
Alertmanager: --cluster.listen-address= (clustering off); route (group_by, group_wait, group_interval,
            repeat_interval, matchers), inhibit_rules, webhook receivers
GET /api/v2/alerts?filter=alertname="..."  (status.state, inhibitedBy, silencedBy)
POST /api/v2/silences, DELETE /api/v2/silence/{id}, POST /-/reload, GET /metrics
amtool check-config, amtool config routes test
```

The routing part of the lab's configuration (an excerpt; the receivers are four webhook URLs):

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
      group_wait: 1s
      group_interval: 5s
      repeat_interval: 10s
    - matchers: ['service="flap"']
      receiver: flap
      group_by: [alertname]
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
3. Set the flap route's group_wait to 30s and group_interval to 5m and rerun section 5. How many notifications
   does `Flappy` produce, and how many episodes does Prometheus still record?
4. Set `--rules.alert.resend-delay=10s` on Prometheus and rerun section 6. How long does the Watchdog survive
   the stop now?
5. Remove `--cluster.listen-address=` from Alertmanager. How long does the first Watchdog notification take now?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| One outage, dozens of pages | `group_by` too fine (instance, pod) or no inhibition of cause alerts | Notifications per group; alert labels | Group by service and alert; inhibit tickets by the page; page on the symptom only |
| Page arrives minutes after the problem | `for`, evaluation interval, group_wait, a long group_interval for added alerts | Alert `activeAt` and `startsAt` versus notification time | Shorter `for` on fast-burn pages; review timers per route |
| The same incident is re-sent every few hours | repeat_interval shorter than the time to fix | Notification log | Longer repeat_interval for that route; a paging tool deduplicates by the group key, so a repeat updates the open incident rather than paging again |
| Pages that resolve themselves | Threshold at the noise level; no `for` or `keep_firing_for` | Load report and `ALERTS`: episodes under a minute | Raise or smooth the threshold; burn rates over windows; delete if nobody acts |
| Alerts go to the wrong team | Route order, a missing `continue`, a missing `team` label | `amtool config routes test` | Route tests in CI; required labels in rule review |
| Alerts visible in Alertmanager but nobody notified | Silenced or inhibited; a forgotten silence; an inhibit rule with missing `equal` labels | `/api/v2/alerts` state, `silencedBy`, `inhibitedBy` | Silences with short end times and comments; review active silences and inhibit rules |
| Nothing pages during a real outage | Prometheus or Alertmanager down, network, a broken receiver | No Watchdog notifications; `alertmanager_notifications_failed_total` | External dead man's switch; alert on notification failures; Alertmanager HA |
| An alert never fires | `for` longer than the condition lasts; rule never matches (labels, staleness) | Rule state in the Prometheus UI, `ALERTS` series | Unit tests with `promtool`; shorter `for` or `keep_firing_for` |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Coarse `group_by` | Fewer, fuller notifications | One notification can hide a second, unrelated problem in the same group |
| Long group_wait / group_interval | Complete first notifications; inhibition has time to apply; flaps absorbed | Later pages; changes to an open group arrive late |
| `for` | Blips never page | Delay on every real page; misses fast-flapping problems |
| `keep_firing_for` | One alert per flapping problem | Alerts outlive the problem; resolved notifications come late |
| Symptom-only paging | Few, meaningful pages | Causes found later, by people with dashboards |
| Burn-rate pages (G2) | Pages tied to user impact and budget | Need an SLO and enough traffic |
| Alertmanager | Open, label-driven, testable, HA by gossip | Routing in YAML; schedules, acknowledgement and escalation need another tool |
| Grafana alerting or a vendor | Alert rules next to dashboards, schedules and escalation built in | Another place where alert logic lives; tool lock-in |

## Production concerns

- **High availability.** Run two or three Alertmanagers as a cluster (`--cluster.*` flags), and have every
  Prometheus send its alerts to all of them: alerts are not gossiped, only the notification log and silences
  are. Each peer waits its position times `--cluster.peer-timeout` (15 s by default) before sending and then
  checks the shared log, so normally one notification goes out; delivery is at least once, and a partition can
  produce duplicates (documentation and source). A clustered Alertmanager also waits for the cluster to settle
  after starting: in an earlier run with the default clustering, the first Watchdog notification came 9 s after
  the alert started, against 1 s with clustering off.
- **Escalation and schedules.** Alertmanager sends; a paging tool (PagerDuty, incident.io, Grafana IRM and the
  like) handles schedules, acknowledgement, escalation to a secondary after a timeout, and deduplication of
  repeats by the group key. Test escalation on purpose.
- **Ownership.** Every rule has a `team` label and a runbook; routes are per team; a page without an owner is
  deleted. Review new paging rules like code, including their expected use of the pager budget.
- **Alert reviews.** Weekly, the on-call hands over with the load report: which pages, which were acted on,
  which to fix, tune or delete. Track pages and incidents per shift as metrics of their own.
- **Maintenance.** Silences for planned work with an end time and a comment; `time_intervals` referenced from a
  route's `mute_time_intervals` for recurring windows (the top-level `mute_time_intervals` is deprecated, and
  routes do not inherit them; documentation).
- **People.** A sustainable rotation has enough people (the SRE book's eight for one site), follow-the-sun where
  teams span time zones, a handover and shadowing for new members, time off or compensation after a bad night,
  and a cap on pages; these are design decisions, not perks.
- **The path itself.** External dead man's switch (its receiver needs no resolved notifications), an alert on
  `alertmanager_notifications_failed_total`, and a test page through the real receiver after every change to
  the configuration.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "More alerts mean better coverage." | More pages mean slower response to the one that matters; alert on symptoms, investigate causes. |
| "`for: 5m` makes an alert reliable." | It delays every page by 5 min and still misses a problem that flaps faster than 5 min; `keep_firing_for` is for flapping. |
| "Alertmanager sends each alert once." | It sends per group, at ticks, for changes and after repeat_interval; the lab's 50 alerts were one notification or 50. |
| "Every flap is a page." | Alertmanager samples a group at its ticks; five flaps in Prometheus became a few notifications in the lab, and with the default timers can become none. |
| "When Prometheus dies, its alerts resolve." | They stay firing in Alertmanager until their end time, up to 4 min after the last send with the default resend delay. |
| "Silences and inhibition delete alerts." | Both only mute notifications; the alerts stay in Alertmanager and the API. |
| "A quiet pager means a healthy system." | It can mean a dead alerting path; only an external dead man's switch can tell the difference. |
| "On-call pain is a people problem." | Pager load is measurable and mostly comes from alert design; fix the alerts first. |

## Interview section

### Say it out loud (about 60 seconds)

> A good page is urgent, actionable and visible to users, so I page on symptoms such as error rate, latency or an
> SLO burn rate, and send causes like a full disk or a dead pod to tickets and dashboards. Between the rule and
> the phone is Alertmanager: a routing tree where the first match wins, grouping, three timers, inhibition and
> silences. In a lab, fifty failing instances became one notification grouped by service and fifty grouped by
> instance; the first waited group_wait, added alerts waited for the next group_interval tick, and an unchanged
> group repeated after repeat_interval. A service-level page inhibited all fifty instance tickets. A condition
> that Prometheus fired five times became a few notifications, because Alertmanager samples groups at its ticks;
> `for: 10s` never fired and `keep_firing_for` made it one alert. When Prometheus died, Alertmanager kept the
> always-firing Watchdog alive for minutes, so the dead man's switch must watch for missing notifications from
> outside. For on-call health I measure pages per shift, the share acted on and self-resolving pages, and keep
> incidents well under the SRE book's ceiling of two per 12-hour shift.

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
*How many levels?* Two: page (high urgency) and ticket (low urgency).

</details>

**Q2. What do group_wait, group_interval and repeat_interval do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Alertmanager's timing, from which notification latency and volume follow.

**Strong answer.** Alerts are grouped by `group_by`, and each group has its own timers. group_wait (30 s by
default) delays the first notification so that related and inhibiting alerts can arrive; group_interval (5 min)
is the tick at which changes to the group are sent; repeat_interval (4 h) resends an unchanged group, checked at
those ticks, so it comes at the tick on or just after it. In a lab with 5 s, 10 s and 1 min, the first
notification came 5 s after the alerts started, 40 added alerts went out at the next tick (15 s),
and the unchanged group again at 75 s. So a new alert in an open group can wait a whole group_interval,
which matters for pages.

**Follow-ups.** *Why not group_wait 0?* The first page would carry one alert of fifty and inhibition might not
have applied yet. *What resets the repeat?* Any notification that is actually sent: new firing alerts, or newly
resolved ones on a receiver that sends resolved notifications.

</details>

### Senior

**Q3. An alert flaps and pages ten times a night. What do you do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** `for`, `keep_firing_for`, Alertmanager's timers, and whether the alert should exist.

**Strong answer.** First, whether it should page at all: if it resolves itself before anyone can act, it is not
actionable, and the threshold sits in the noise. If the signal is right, I damp it. `for` makes the condition
hold for a time before firing, which removes blips but delays every page and never fires for a problem that
flaps faster than `for`; `keep_firing_for` holds a firing alert for a time after it clears, so a flapping
problem becomes one alert. In a lab where a condition was on 6 s in every 12 s, Prometheus fired the plain rule
five times and Alertmanager sent 2 firing notifications, because it samples the group at its ticks;
`for: 10s` never fired, and `keep_firing_for: 30s` was one alert that resolved once. Better still, alert on a
rate or a burn rate over a window, which is smooth by construction.

**Follow-ups.** *Downside of `keep_firing_for`?* The resolved notification comes late, and an alert can outlive
the problem. *Both together?* Yes: `for` against blips, `keep_firing_for` against gaps.

</details>

**Q4. A database outage produced a page from every service that uses it. How do you design that away?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Grouping, inhibition and routing as a design, and inhibition's sharp edges.

**Strong answer.** Three tools. Page only on the user-facing symptom at one level of the stack, so lower layers
open tickets. Group by service and alert name, so each service sends one notification, not one per instance: in
a lab, fifty instance alerts were one notification grouped by service and fifty grouped by instance. And inhibit
dependants: while the database's own alert fires, an inhibit rule mutes the dependants' alerts that share an
`equal` label (a dependency or cluster label); in the lab a service page muted all fifty instance tickets, which
Alertmanager still listed as suppressed. The sharp edges: source and target matchers must be disjoint (an alert
matching both sides cannot be inhibited by alerts that also match both, so "pages mute pages" needs, say,
`alertname="DatabaseDown"` against `alertname!="DatabaseDown"`); `equal` labels missing on both sides count as
equal; the source must fire before the targets' group is sent; and muted alerts must stay visible to the
responder.

**Follow-ups.** *Inhibition versus silence?* Configuration for a known relationship versus a person's
time-boxed decision. *What if the source alert is flapping?* The targets flap with it; damp the source.

</details>

### Staff

**Q5. You take over a rotation that gets 40 pages a week and people are leaving it. What is your plan?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Measuring pager load, prioritising fixes, and the human side.

**Strong answer.** Measure first: for a month of pages, per alert, the count, incidents, off-hours share, time to
acknowledge and to mitigate, whether anyone acted, and how many resolved on their own; the paging tool's export
and Prometheus's `ALERTS` series are better sources than memory. Then cut: delete alerts nobody acts on, turn
cause alerts into tickets, damp or reshape flapping ones, group and inhibit duplicates, and replace threshold
pages with SLO burn-rate pages where an SLO exists. Aim for incidents well under the SRE book's ceiling of two
per 12-hour shift (it expects a median of zero), track pages and incidents per shift with a weekly review at
handover, and require an owner, a runbook, a review and an estimate of pager-budget use for every new paging
rule. Fix the rotation too: enough people (the book derives eight for one site), follow-the-sun where possible,
escalation to a secondary, time off or compensation after bad nights; and if a service stays too noisy, the
team can hand the pager back to its developers until it is fixed. Finally, check the path: an external dead
man's switch, because a quiet pager can also be a broken one.

**Follow-ups.** *Which alert first?* The one with the most pages and the least action. *How do you keep it
fixed?* A pager budget, alert reviews, and rule changes reviewed like code.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Page if | urgent, actionable, user-visible, needs judgement, not already paged |
| Group | `group_by: [alertname, service]` (measured: 50 alerts -> 1 notification; by instance -> 50) |
| Timers (defaults) | group_wait 30s, group_interval 5m, repeat_interval 4h (repeat at the tick on or after it) |
| Routing | first matching child route wins unless `continue: true`; `amtool config routes test` |
| Inhibit | page mutes its tickets, `equal: [service]` (measured: 50 suppressed); disjoint matchers |
| Flapping | Alertmanager samples at ticks (measured: 5 firings -> 2 firing notifications); `for` against blips; `keep_firing_for` against gaps |
| Dead Prometheus | alerts stay firing until end time = last send + 4 x max(eval interval, resend delay 1m) |
| Dead man's switch | always-firing Watchdog to an external check that pages on silence |
| Load | incidents per 12 h shift well under 2 (SRE book ceiling, median 0); share acted on; self-resolving |

## Self-check

1. Fifty pods of one service fail at once. With `group_by: [alertname, pod]`, how many notifications? With
   `[alertname, service]`?
2. An alert joins an open group 1 s after a notification. With group_interval 5 min, when is it sent?
3. Why can `for: 10m` make an alert never fire during a real problem?
4. Prometheus crashes. Why does the Watchdog keep firing in Alertmanager, and for about how long by default?
5. Name three numbers you would track for on-call health, and the one you would look at first to cut pages.

<details markdown="1"><summary>Answers</summary>

1. Fifty (one group per pod); one (one group carrying fifty alerts).
2. At the next group_interval tick, just under 5 min later (it is a change to the group).
3. If the condition clears even briefly before 10 min, the pending alert resets; a flapping problem never holds
   for 10 min.
4. Each send gives the alert an end time 4 x max(evaluation interval, resend delay) ahead; with a short evaluation
   interval and the default 1 min resend delay, 4 min after the last send, which came up to a minute before the
   crash.
5. Pages and incidents per shift, share acted on, self-resolving pages, off-hours pages, repeats; first the
   alerts with the most pages and the least action (self-resolving ones).

</details>

## Sources

- Alertmanager v0.35.0 configuration reference (routes, `continue`, `group_by: ['...']`, timers, inhibition
  rules and their `equal` and self-inhibition semantics, `send_resolved` per receiver, time intervals) and
  concepts (grouping, inhibition, silences, high availability).
  <https://prometheus.io/docs/alerting/latest/configuration/>,
  <https://prometheus.io/docs/alerting/latest/alertmanager/>
- Alertmanager source v0.35.0: default route options `dispatch/route.go`; group flush and immediate flush of old
  alerts `dispatch/dispatch.go`; when a notification is sent `notify/dedup_stage.go`; the notification log
  `nflog/nflog.go`; cluster wait and settle `notify/cluster_stages.go`; flags `cmd/alertmanager/main.go`
  (`--cluster.listen-address`, `--cluster.peer-timeout` 15s). <https://github.com/prometheus/alertmanager/tree/v0.35.0>
- Prometheus v3.16.0: alerting rules (`for`, `keep_firing_for`)
  <https://prometheus.io/docs/prometheus/latest/configuration/alerting_rules/>; source `rules/alerting.go`
  (end time 4 x max(interval, resend delay), resend of resolved alerts for 15 min, keep-firing logic) and
  `cmd/prometheus/main.go` (`--rules.alert.resend-delay` 1m). <https://github.com/prometheus/prometheus/tree/v3.16.0>
- Prometheus, "Alerting" best practices. <https://prometheus.io/docs/practices/alerting/>
- Rob Ewaschuk, "My Philosophy on Alerting" (linked from the Prometheus practices page).
- Google SRE book: chapter 6 "Monitoring Distributed Systems" (symptoms versus causes, questions for paging
  rules), chapter 11 "Being On-Call" (25% on-call, at most two incidents per 12-hour shift, six hours per
  incident, team sizes, response times, compensation). <https://sre.google/sre-book/monitoring-distributed-systems/>,
  <https://sre.google/sre-book/being-on-call/>
- Google SRE workbook: "On-Call" (pager load, a team over its pager budget) and "Alerting on SLOs".
  <https://sre.google/workbook/on-call/>, <https://sre.google/workbook/alerting-on-slos/>
- Lab: `labs/14-slo-burn-rate/run-g10.sh`, `alerting/hook.py`, `alerting/notes.py`, runs 6 and 7.
