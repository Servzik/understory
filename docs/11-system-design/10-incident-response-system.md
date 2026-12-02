# K10 Design: an incident-response and on-call system

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [K0](00-method-and-rubric.md) (the method); [G1](../07-observability-sre/01-slis-slos-error-budgets.md)
and [G2](../07-observability-sre/02-burn-rate-alerting.md) (SLOs and burn-rate alerts, measured);
[G10](../07-observability-sre/10-alert-design-on-call.md) (Alertmanager routing, grouping, timers, the dead man's switch,
measured); [G11](../07-observability-sre/11-incident-command-postmortems.md) (an incident drill, roles, postmortems).

**Progress**

- [ ] I can run prompt SD-28 ("an incident-response system for a 300-engineer organisation") in 45 minutes
- [ ] I can design the path from a symptom to a person, and say how each link fails
- [ ] I can explain Alertmanager high availability and the two ways to misconfigure it, with measurements
- [ ] I can design on-call load, escalation and the incident process around it
- [ ] I ran the lab and can explain every PASS line

## Why this exists

Every other system in Part K depends on this one working on its worst day. An incident-response system turns "users
are hurting" into "the right person is working on it" quickly. It then runs the response well and makes sure the same
thing is less likely next time. Its failure modes are quiet ones. A page that never arrives looks like a quiet night,
and a page that arrives twice teaches people to ignore pages. This chapter works prompt SD-28 of the
[design bank](../interview-bank/system-design.md) through K0's structure. Part G measured alert routing, burn rates and
a drill. The lab measures the redundancy of the notification path itself: what clustered Alertmanagers do when one
fails, and what the two common misconfigurations do.

## Mental model

```text
 detect      SLIs and burn-rate alerts on user symptoms (G1, G2); a few cause alerts for imminent failure
 route       Alertmanager: routing by owner, grouping, inhibition, silences, timers (G10); HA as a cluster
 notify      paging service: schedules, escalation, acknowledgement; a second channel
 respond     incident roles (commander, operations, communications), a channel, a status page, runbooks (G11)
 learn       blameless postmortems, actions tracked to done, alert and runbook fixes
 watch the   dead man's switch (G10); meta-monitoring outside the stack
 watcher
```

## How it actually works

### The lab

`labs/21-system-design/run-k10.sh` runs Prometheus 3.16 with an alert that always fires, repeating every 10 seconds.
It sends that alert to three pairs of Alertmanager 0.35:

- **a**: clustered, and Prometheus sends to both members. This is what the Alertmanager README requires.
- **b**: clustering turned off, and Prometheus sends to both.
- **c**: clustered, but Prometheus knows only one member, as if a load balancer sat in front.

A webhook receiver records every notification and which Alertmanager sent it. After 60 seconds with all members up,
the script stops one member of a and one of c, then counts for another 60 seconds. Figures are from runs 2 and 3 (one
check of five conditions, passed in each); run 1 gave the same.

### Clarify (minutes 0-5)

- **Pain today**: missed pages, too many pages, chaotic incidents, slow recovery, postmortems that change nothing?
- **Scale**: teams, services, rotations; pages a week; incidents a month.
- **Ownership**: does every service have an owner and a rotation?
- **External duties**: customer communication, regulators, SLAs.
- **Tools**: existing paging service, chat, status page?

### Numbers (minutes 5-10)

```text
pages per on-call shift      a common target is a handful at most (practice); measure, do not guess (G10)
time to notify               rule evaluation + for: + group_wait + notification (G10 measured each timer)
time to detect a dead stack  up to the alert's end time after the last send (G10: about 4 minutes) + the watcher's
                             threshold
notification duplicates      0 with a correct HA pair; 2 per repeat without clustering (measured)
```

### Interface (minutes 10-15)

Alert rules and routes in Git, labelled with owner and severity. Runbook links on every page. A paging service with
schedules per team. An incident tool or channel template that assigns roles. A status page hosted outside production.
A postmortem template whose actions are tickets with owners and dates.

### High-level design (minutes 15-27)

```text
 Prometheus per cluster (rules, burn-rate alerts) --sends to ALL--> Alertmanager cluster (2-3, gossip, zones)
        |                                                                   | route by owner label
        | dead man's switch (always firing)                                 v
        +--------------------------------------------------> external watcher -> pages if it stops
                                                             paging service (schedules, escalation, ack)
                                                                   | primary + secondary channel
                                                                   v
                                         incident: commander, ops, comms; status page outside prod
                                         postmortem: blameless, actions tracked
```

### Deep dive 1: making the notification path redundant (measured)

```text
notifications in 60 s, alert repeating every 10 s
setup                                    all members up                  one member stopped
a. clustered, Prometheus sends to both   4 (all from am1)                4 (all from am2)
b. not clustered, sends to both          10-12 (5-6 from each)           9-12 (both still running)
c. clustered, Prometheus sends to one    4 (from am5)                    0
(measured, runs 2 and 3)
```

- **Setup a is the documented design.** The README says not to load-balance between Prometheus and its
  Alertmanagers but to send all alerts to all of them. The cluster deduplicated: one member sent each notification.
  When it stopped, the other took over with no gap visible at this resolution, and no duplicates.
- **Setup b doubled every page.** Without clustering, each Alertmanager notified independently. Duplicate pages train
  people to ignore pages (practice). With three unclustered instances there would be three.
- **Setup c went silent.** Prometheus sent only to am5. When am5 stopped, its clustered peer am6 was running but had
  never received the alert, so it had nothing to send. The README says Alertmanager expects every alert to be sent to
  every member; a load balancer in front breaks that.
- **Unexplained**: the clustered pairs sent 4 notifications a minute where each unclustered instance sent 5 or 6
  with the same timers. The lab does not show why; treat repeat timing in a cluster as something to measure in your
  own setup.

The alerting stack's own death is caught by the dead man's switch. G10 measured that a stopped Prometheus stays
invisible to Alertmanager for about four minutes, because each sent alert carries an end time
([G10](../07-observability-sre/10-alert-design-on-call.md#when-the-alerting-path-itself-dies-measured)). The external
watcher therefore runs outside the cluster, network and provider it watches.

### Deep dive 2: what pages, and how often (earlier measurements)

Page on user-facing symptoms with multi-window burn-rate alerts. G2 measured how fast and slow burns trigger, and the
edge cases: a blip, a gap, low traffic ([G2](../07-observability-sre/02-burn-rate-alerting.md)). Group by service so
one incident is one page, and inhibit lower severities during a page. G10 measured routing, grouping, the three timers,
inhibition, silences and flapping ([G10](../07-observability-sre/10-alert-design-on-call.md)). Measure the load: pages
per shift, out-of-hours pages, and the share that were actionable. Every non-actionable page is a bug to fix.

### Deep dive 3: running the incident (earlier measurements, documentation)

G11's drill showed where minutes go (detection, decision, mitigation) and why mitigating first and verifying beats
root-causing first ([G11](../07-observability-sre/11-incident-command-postmortems.md#mitigate-first-and-verify-measured-with-the-costs-computed)).
Roles: an incident commander who coordinates and does not debug, operations, and communications. A status page
hosted apart from production (SD-30), updated by the communications role. Postmortems are blameless, and their actions
are tickets with owners and dates, reviewed until done
([G11](../07-observability-sre/11-incident-command-postmortems.md#postmortems-that-change-something-documentation-and-practice)).

### Failure analysis (minutes 37-42)

```text
 Alertmanager member down   clustered + Prometheus sends to all: no loss, no duplicates (measured)
 sent to one member only    that member down: silence (measured); never put a load balancer in front
 no clustering              duplicate pages (measured 2 per repeat)
 Prometheus down            alerts stop; Alertmanager notices only after the end time (G10: ~4 min); a dead
                            man's switch to an external watcher
 paging service down        secondary channel (chat, SMS); the watcher alerts on missing heartbeats
 alert storm                grouping, inhibition; page on symptoms, not every cause
 on-call overload           measure pages per shift; fix or delete noisy alerts; follow-the-sun if needed
 status page in prod        shares the outage: host it separately (SD-30)
```

### Operations (minutes 42-45)

On-call health metrics: pages per shift, out-of-hours pages, acknowledgement times, actionable share. A weekly review
of every page. Quarterly game days that test the paging path end to end, including the dead man's switch and an
Alertmanager failure. Postmortem action burn-down.

## Hands-on

```bash
bash labs/21-system-design/run-k10.sh      # about 3 minutes; Docker, Python 3
```

What the lab used:

```text
prometheus    3.16.0: rule_files, alerting.alertmanagers with three static target lists
alertmanager  0.35.0: --cluster.listen-address (empty disables HA), --cluster.peer; route with group_wait 1s,
              group_interval 5s, repeat_interval 10s; webhook_configs; GET /api/v2/status (cluster status, peers)
python        a webhook receiver logging each notification with its sender's address
```

Break-it exercises (predict first):

1. Add a third member to setup a and stop two. What is sent?
2. Start setup b with three unclustered members. How many notifications per repeat?
3. Block the cluster port between am1 and am2 (both stay up). What do they send?
4. Stop Prometheus. How long until setup a stops notifying, and what does the receiver see last?
5. Put HAProxy in front of setup c's two members and point Prometheus at it. What happens when one stops?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Every page arrives twice | Alertmanagers not clustered (or the cluster split) | Two senders per notification (measured) | Cluster them; check `/api/v2/status` peers |
| Pages stopped after one Alertmanager died | Prometheus sent to that member only | Peer running but no alerts (measured) | List every member in Prometheus; no load balancer |
| Quiet night that was an outage | Prometheus or Alertmanager down | Dead man's switch missing | External watcher on the heartbeat |
| On-call burnt out | Too many non-actionable pages | Pages per shift, actionable share | Symptom-based alerts, delete noise |
| Incident chaos | No roles, everyone debugging | Timeline gaps | Commander, ops, comms; runbooks |
| Same incident repeats | Postmortem actions not done | Action tracker | Owners, dates, review until done |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Self-hosted Alertmanager cluster | Control, in-cluster routing | HA to configure correctly (measured pitfalls) |
| Managed alerting / paging service | Less to run | Cost, data leaves, limits |
| Symptom alerts (SLO burn) | Few, meaningful pages | Causes found after paging, via dashboards |
| Cause alerts | Earlier warning for some failures | Noise, duplicates |
| Automatic incident declaration | Speed | False alarms; people still decide |
| Follow-the-sun rotations | No night pages | Handoffs; needs teams in several time zones |

Default for SD-28: burn-rate alerts on SLIs, Alertmanager as a cluster of 2-3 members across zones with every
Prometheus sending to all, a dead man's switch to an external watcher, a paging service with escalation and a second
channel, defined incident roles, an external status page, and blameless postmortems with tracked actions.

## Production concerns

- **Test the paging path** like any other critical path: game days, synthetic pages, the dead man's switch.
- **Check HA configuration**: cluster peers visible, every member listed in every Prometheus.
- **On-call health** as a metric with an owner.
- **Runbooks** linked from every page, kept current by the people paged.
- **Postmortem actions** tracked to done.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Two Alertmanagers means redundancy." | Not clustered, they doubled every page; sent to one only, the pair went silent when it stopped (measured). |
| "Put a load balancer in front of Alertmanager." | The README says send to all members; behind one, the surviving peer had no alert to send (measured). |
| "No pages means no problems." | A dead alerting path is silent: a dead man's switch watched from outside catches it. |
| "More alerts, more safety." | Noise trains people to ignore pages; page on symptoms. |
| "The incident commander fixes the problem." | The commander coordinates; others operate and communicate. |

## Interview section

### Say it out loud (about 60 seconds)

> Detect on user symptoms with burn-rate alerts. Route by owner through Alertmanager. Page through a service with
> escalation and a second channel. Run incidents with a commander, operations and communications, and close with
> blameless postmortems whose actions are tracked. The notification path needs its own redundancy. In a lab, a
> clustered Alertmanager pair that Prometheus sent to in full gave each page once and carried on when one member
> stopped. Without clustering every page came twice. With Prometheus sending to only one member, as behind a load
> balancer, stopping that member silenced the alert although its peer was running. And a dead man's switch, watched
> from outside, catches the stack's own death, which Alertmanager alone notices only minutes later.

### Fundamental

**Q1. How do you make Alertmanager highly available?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The exact HA model.

**Strong answer.** Run two or three members as a cluster, so that one member sends each notification (the lab's clustered pair
deduplicated). Configure every Prometheus to send every alert to every member, with no load balancer in
front, as the README says. I measured both mistakes: unclustered members each sent every notification (twice the
pages), and with Prometheus sending to one member only, stopping it silenced the alert even though its clustered peer
was up, because that peer never received the alert.

**Follow-ups.** *How do you check it?* `/api/v2/status` shows cluster status and peers.

</details>

**Q2. What is a dead man's switch?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Monitoring the monitoring.

**Strong answer.** An alert that always fires, routed to an external watcher that pages when the notifications stop.
It catches a dead Prometheus, Alertmanager or notification path. G10 measured that Alertmanager kept the alert alive
for about four minutes after Prometheus stopped, because of the end time Prometheus sets, so detection is that plus the
watcher's threshold. The watcher must live outside the stack, network and provider it watches.

**Follow-ups.** *Why not alert on Prometheus's own `up`?* A second Prometheus can, but something outside must watch
the whole path.

</details>

### Senior

**Q3. Every page arrives twice. Diagnose it.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** HA misconfiguration from symptoms.

**Strong answer.** Two Alertmanagers notifying independently: clustering off, or the cluster split (blocked gossip
port, wrong peers, a label mismatch). Check `/api/v2/status` on each for cluster status and peer count, and the sender
of each duplicate. In my lab, unclustered members sent 5-6 notifications each per minute for the same alert where a
clustered pair sent 4 in total. Fix the cluster, keeping both TCP and UDP open on the cluster port, which the README
says are needed.

**Follow-ups.** *Could Prometheus cause it?* Two Prometheus servers with different external labels send what look
like different alerts.

</details>

**Q4. How do you reduce on-call load without missing incidents?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Alert quality as a system.

**Strong answer.** Measure first: pages per shift, out-of-hours pages, actionable share. Replace cause alerts with
burn-rate alerts on user-facing SLIs; keep a few cause alerts for imminent failures (disks filling). Group by service,
inhibit lower severities during a page, review every page weekly and fix or delete the noisy ones. Make runbooks
current. Measure again.

**Follow-ups.** *Who owns it?* Each team's rotation, with the platform providing the tooling and the metrics.

</details>

### Staff

**Q5. Design incident response for a 300-engineer organisation.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Process and system together.

**Strong answer.** Ownership first: every service has an owning team and a rotation. Detection: SLOs and burn-rate
alerts per service, rules in Git. Routing: Alertmanager clusters with every Prometheus sending to all members, routes
by owner label, grouping and inhibition. Paging: a service with schedules, escalation, acknowledgement tracking and a
second channel. A dead man's switch watched from outside the stack. Response: defined roles, a channel per incident, an
external status page. Learning: blameless postmortems with tracked actions. Health: pages per shift and actionable share
reviewed monthly. Game days that test the path end to end, including an Alertmanager failure.

**Follow-ups.** *What would you measure in the first month?* Pages per shift and time from symptom to acknowledgement.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Path | SLI burn-rate alert -> Alertmanager cluster (send to all) -> paging (escalation, second channel) -> roles |
| HA (measured, 60 s, 10-s repeat) | clustered + send to all: 4, then 4 from the survivor · unclustered: 10-12 (duplicates) · send to one: 4, then 0 |
| Send to all | the README requires every alert to reach every member; a peer that never got it sends nothing (measured) |
| Dead stack | dead man's switch to an external watcher; Alertmanager notices a dead Prometheus only after ~4 min (G10) |
| Incident | commander (coordinates), ops, comms; status page outside prod; blameless postmortems, tracked actions |

## Self-check

1. Why did setup c go silent although am6 was running and clustered with am5?
2. What do duplicate pages tell you about the Alertmanager setup?
3. Why must the dead man's switch be watched from outside the stack?
4. What does the incident commander not do?
5. Which on-call health metrics would you report monthly?

<details markdown="1"><summary>Answers</summary>

1. Prometheus sent alerts only to am5, so am6 never received the alert and had nothing to send; the README requires
   sending every alert to every member.
2. Members notifying independently: clustering off or split.
3. If it runs inside, it fails with the stack it watches and cannot page about it.
4. Debug hands-on; the commander coordinates, decides and delegates.
5. Pages per shift, out-of-hours pages, acknowledgement time, actionable share.

</details>

## Sources

- Alertmanager README: high availability (cluster flags, TCP and UDP on the cluster port, send all alerts to all
  Alertmanagers, no load balancing, disabling HA). <https://github.com/prometheus/alertmanager>
- Prometheus documentation: Alertmanager (grouping, inhibition, silences, high availability).
  <https://prometheus.io/docs/alerting/latest/alertmanager/>
- Handbook: [G1](../07-observability-sre/01-slis-slos-error-budgets.md), [G2](../07-observability-sre/02-burn-rate-alerting.md),
  [G10](../07-observability-sre/10-alert-design-on-call.md), [G11](../07-observability-sre/11-incident-command-postmortems.md).
- Lab: `labs/21-system-design/run-k10.sh` and `k10/`; runs 2 and 3.
