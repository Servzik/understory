# Lab: SLOs, burn-rate alerts, Prometheus internals, PromQL and Grafana

**Status: tested.** `run-g1.sh` (5 checks) passed 5/5 on its seventh and eighth runs on 2026-11-24
(`prom/prometheus:v3.16.0`), with identical figures. Runs 1 to 6 were of earlier versions; see below.
**Time:** about 2 minutes to run, 45 minutes to read the output and try the break-it exercises.
**Teaches:** G1 and G2; `run-g3.sh`, `run-g4.sh` and `run-g6.sh` (below) teach G3, G4 and G6.

## Prerequisites

Docker and Python 3 (the handbook's `.venv` is used when present). No cluster: the lab generates seven days
of synthetic request counters at one sample a minute, each sample holding the requests of the minute
before it, for eight scenarios and three random seeds (fixed, so every run produces the same data and the
generator's values are the ground truth). It backfills them into a Prometheus TSDB with `promtool tsdb
create-blocks-from openmetrics`, starts Prometheus on that TSDB, and evaluates expressions with range
queries through its HTTP API (Python's urllib). That replays days of alert behaviour in seconds; the
timestamps end at the current hour so the data falls inside Prometheus's default 15-day retention.

A range query gives each expression's value at each minute, as an instant query would; section 4 checks
that against promtool's rule engine. Alert state beyond `for:`, evaluation intervals offset from scrapes,
and Alertmanager's grouping and notification are not exercised.

## Run it

```bash
bash labs/14-slo-burn-rate/run-g1.sh
KEEP=1 bash labs/14-slo-burn-rate/run-g1.sh   # keep Prometheus (container g1-prom) on http://localhost:9093
```

Each run works in `labs/14-slo-burn-rate/out/g1-DATE-TIME/` (ignored by Git), which keeps the generated
`data.om`, the TSDB, `truth.txt` (what was generated), the rules, and the promtool tests (`t-*.yml` for
section 5, `x-*.yml` for section 4).

| Section | What it does | Measured (runs 7 and 8; ranges across the three seeds) |
|---|---|---|
| 0. Setup | eight scenarios at 10 requests a second with 0.05% background errors: `baseline`, `outage` (100% for 10 min), `fast` (2% for 2 h), `medium` (0.7% for 12 h), `slow` (0.2% for 2 days), `blip` (100% for 1 min), `gap` (no samples for 30 min), `lowtraffic` (about 10 requests an hour, one failure); incidents start at day 4 | 483,660 samples, 85 blocks |
| 1. Budget arithmetic (computed) | budgets per 30 and 7 days for 99% to 99.999%, and the highest possible burn | 99.9%: 43.2 min, 25,920 failed requests at 10 rps; 99.999%: 26 s; 14.4x reachable only above 93.06% |
| 2. SLI shapes | a 10-minute outage against a request-based and a time-based budget (computed); a latency SLI at 300 ms with buckets at 0.25 and 0.5 s (measured, against the generator's truth) | 6.9% or 69.4% versus 23.1%; true share under 300 ms 0.805, `le="0.25"` 0.754, `le="0.5"` 1.000, `histogram_fraction` 0.803; p99 0.490 s against a true 0.442 s |
| 3. Burn-rate expressions | range queries at one-minute steps for six rules (naive 5 m and 1 h thresholds, a single 1 h window, two windows, the page set, the ticket set) over every scenario and seed: first true minute, budget spent by then, firing episodes, last true minute after the incident ends; then the blip, gap and low-traffic edges, with and without a minimum-count guard | naive 5 m: 388 to 422 episodes on noise in six days, the others 0; page set: outage 1 min, 20x 40 to 43 min (1.93 to 2.02% spent), 7x 294 to 321 min (4.89 to 4.95%, 4 to 13 episodes), 2x never; ticket set: 2x after 1,443 to 1,446 min; after the outage, 1 h alone true for 59 min more, with 5 m 4 min; blip pages; gap empties the ratios, `absent_over_time` fires; low traffic 123x, guard 0 min, unmatched guard no series |
| 4. Cross-check | the two-window expression on 101 minutes of the outage scenario's samples, through promtool's rule engine | fired 1 to 13 min after onset, the same minutes as the range queries |
| 5. promtool | first firing minute of a fast-burn alert with and without `for: 2m`, by testing each minute | minute 61 and 63; a test expecting minute 62 failed |

What the earlier runs taught:

- **Run 1** failed two checks on script bugs (a spacing mismatch in the budget-table check, a parser that
  missed the "two windows" block) and reported 0% budget spent at detection, because a one-minute
  `increase()` over one-minute samples holds a single sample; budget spent is now computed from the raw
  counter values.
- **Runs 2 and 3** passed 4 of 4, but an independent review found the lab too thin: one seed, no blip or
  gap scenarios, a latency generator with no requests between 200 and 300 ms (so the 250 ms bucket happened
  to give the right answer), samples stamped so that detection read "0 minutes", and no check that range
  queries match the rule engine. The lab was rebuilt with three seeds, eight scenarios, a guard test,
  episode counts and the cross-check.
- **Run 4** passed 5 of 5 but measured "still firing after the incident" at the end of the first firing
  episode, which gave negative values when an alert flapped; it now reports the last true minute within
  12 hours after the incident ends, plus the number of episodes.
- **Runs 5 and 6** passed with identical figures; one unlabelled number in section 4's output was then
  labelled, so runs 7 and 8 are the final runs.

## Break it

See the break-it exercises in G1 and G2: a bucket at 300 ms, 4xx as errors, more background noise,
`keep_firing_for`, a minimum error count for the low-traffic service, traffic at 1,000 requests a second.

## What you should now be able to explain

- 99.9% as minutes and as requests, and why the same outage costs different amounts of each.
- Why a latency SLI needs a bucket at its threshold, and what `histogram_fraction` assumes.
- Where 14.4x, 6x, 3x and 1x come from, how long detection takes, and what each window in a burn-rate
  alert does.
- What burn-rate alerting misses (low traffic, missing data, slow burns), and how to test alert rules.

## Part G3: Prometheus internals (`run-g3.sh`, runs 7 and 8)

**Status: tested.** `run-g3.sh` (9 checks) passed 9/9 on its seventh and eighth runs on 2026-11-24
(Prometheus v3.16.0, Pushgateway v1.11.4, an exporter built from `exporter/` with client_golang v1.25.0
pinned in `go.mod` and `go.sum`, on `golang:1.27.4-alpine`). **Time:** about 8 minutes. Prometheus on
`localhost:9094`, the exporter on 18081, the Pushgateway on 9095; a Docker network `g3-net` and a volume
`g3-data`, all removed at the end (`KEEP=1` keeps them). The helper `promq.py` (standard-library Python) does
every HTTP call. A lock file (`out/g3.lock`) stops a second run, and only the run holding it cleans up.

The exporter exposes `demo_series{id="gG-i"}` gauges (how many, and which generation of label values, set
with `/set?n=N&gen=G`), a histogram with classic and native buckets (`/observe`, with the exact values at
`/truth`), and a flag pair for the staleness test, one of them with an explicit timestamp.

| Section | What it does | Measured (runs 7 and 8) |
|---|---|---|
| 1. Series | 1,000 gauges and a histogram; which series a scrape stores | 1,007 samples per scrape plus 5 scrape series; `job` and `instance` added |
| 2. Memory per series | 0 to 200,000 series; heap and resident memory after two forced GCs | heap 1,009 to 1,011 bytes per head series (R² 0.999), resident 1,476 to 2,068 |
| 3. Churn | 20,000 live series, label values changed four times | head grew by 80,000 (20,000 per change) while `count()` stayed 20,000 |
| 4. Staleness | a series removed, one with an explicit timestamp removed, the target stopped | gone within 4.1 to 4.2 s; the timestamped one present at +299 s, gone at +301 s; all series gone when `up` became 0 |
| 5. Pushgateway | push, wait 30 s, delete | value unchanged with `up` 1 until `DELETE` |
| 6. Limits | config reload adds two jobs with `sample_limit` 1000 while 20,000 series are exposed, one dropping `demo_series` in `metric_relabel_configs` | limited job `up` 0, "sample limit exceeded", nothing queryable, yet 993 series created per new set of label values; relabelled job `up` 1 (20,007 samples scraped, 7 kept) |
| 7. Restarts | SIGTERM, SIGKILL, SIGTERM with `memory-snapshot-on-shutdown`, at about 325,000 head series; samples of one series up to the stop counted before and after | WAL replay 0.45 to 0.49 s; identical counts every time |
| 8. Compaction | restart with hidden 2-minute block flags | 3 blocks; head truncated from about 324,000 to 125,000 to 145,000 series; `promtool tsdb analyze` names `id` |
| 9. GOMEMLIMIT | a 512 MiB container limit, with and without `--no-auto-gomemlimit` | 483,183,820 bytes (90%) by default; Go's no-limit default otherwise |

What the earlier runs taught:

- **Run 1** called Windows Python with a POSIX path to `promq.py` and was stopped; its shell kept running as an
  orphan and, at its own exit, removed run 2's containers (same names), so **run 2** failed. The lock file now
  prevents that.
- **Runs 3 and 4** passed 8 of 8; each churn step added 20,993 series rather than 20,000, and a breakdown by
  job traced the extra to rejected scrapes of the limited job.
- **Run 5** added the GOMEMLIMIT section and counted those series through `/api/v1/series`, which read 0
  (they appeared there only later); the count now comes from the change in `prometheus_tsdb_head_series`.
- **Run 6** passed 9 of 9. An independent review then asked for: the limited jobs to be added only in
  section 6 (so they no longer distort the memory and churn sections); a restart check comparing counts at
  the stop time (the old one would have passed with lost samples); resident-memory slopes; relabelling
  under the limit; waits on the new label generation instead of fixed sleeps; checks that the flag was
  visible before removing it; a lock and leftover volume/network checks; and pinned Go modules. Runs 7 and 8
  are the final runs.

## Part G4: PromQL mastery (`run-g4.sh`, runs 4 and 5)

**Status: tested.** `run-g4.sh` (7 checks) passed 7/7 on its fourth and fifth runs on 2026-11-24 with identical
output (Prometheus v3.16.0; the G3 exporter image, so run `run-g3.sh` first). **Time:** under a minute.
Prometheus on `localhost:9096` (the backfilled data) and 9097 (a live scrape with native histograms), the
exporter on 18082.

Two hours of series with exact values (one sample every 15 s unless noted) are backfilled with promtool and
queried at chosen times, so every result can be checked by hand; backfilled data has no staleness markers.

| Section | Measured |
|---|---|
| 1. `rate`, `irate`, `increase` | 1-minute range held 4 samples (left-open); `increase` of a +1-per-minute counter 1.333, 1.333, 1.333, 0; with `anchored` 1, 1, 1, 1; `rate(x[1m])` at 60 s scrapes empty |
| 2. Resets | `sum(rate())` 1.298 (true 1.333); `rate(sum()[5m:15s])` 9.684 |
| 3. Spike | `irate` 20.07 at the spike, 0.067 one scrape later; maximum over a 60 s-step range query 0.067, over a 15 s step 20.07; `rate(x[5m])` 1.119 at every 60 s step for five minutes after |
| 4. Matching | label mismatch: empty; many-to-one without `group_left`: error; info join with two versions for one instance: "found duplicate series for the match group"; `topk by (instance) (1, build_info)` fixes it |
| 5. No traffic | 0/0 NaN; `NaN > 0.0144` empty |
| 6. Classic quantiles | true p90 0.050 s: `histogram_quantile` 0.099; average of per-instance p90s 0.52; without `le`: empty plus a PromQL warning |
| 7. Native histograms | 100,000 observations: native within 1.4% of exact p50, p90, p99, four classic buckets up to 14.5% off; 35 native buckets, each 1.0905 times the one below |

What the earlier runs taught: **run 1** failed one check on a wrong expectation in the script: across a
counter reset, `sum(rate())` read 1.298, not 1.333, because the requests between the last sample before the
restart and the restart are never seen. **Runs 2 and 3** passed; the review then asked for the `rate`
plateau, the working info-join fix, the missing-`le` warning and the native bucket width to be measured
rather than stated, and runs 4 and 5 are the final runs.

## Part G6: Grafana dashboards as code (`run-g6.sh`, runs 5 and 6)

**Status: tested.** `run-g6.sh` (6 checks) passed 6/6 on its fifth and sixth runs on 2026-11-24 (Grafana
v13.3.1 Open Source, Prometheus v3.16.0, on Docker Desktop for Windows with WSL 2). **Time:** about 6
minutes. Prometheus on `127.0.0.1:9098` (scraping itself and Grafana, with the query log on), Grafana on
`127.0.0.1:13001`; a network `g6-net`; all removed at the end (`KEEP=1` keeps them; the generated admin
password for this local lab is in the work folder, `grafana-admin.txt`, and reaches the container through an
env file). `grafana/gen_dash.py` generates RED dashboards for Prometheus's own HTTP API, and `grafq.py` drives
Grafana's API; no browser is used, so the lab passes the query interval a 1,000-point panel would send.

| Section | What it does | Measured (runs 5 and 6) |
|---|---|---|
| 1. Provisioning | a data source and four generated dashboards from files, through three providers; save one through the API | all four in folders from the file tree and two named folders; saving: HTTP 400 "Cannot save provisioned dashboard" |
| 2. Change detection | edit a title in each provider's file; reload API; delete a file | polling (15 s) 12 to 15 s; watch through the bind mount: never seen in 60 s and no watcher error, then the reload API 2 s; watch inside the container 7 s; deletion 5 to 7 s |
| 3. Query load | the variable request plus one `/api/ds/query` per panel, twice; Prometheus query log, Grafana's `grafana_plugin_request_total`, Prometheus label requests | 7 queries per load from 5 panel requests plus 1 variable request; 7 again on an identical reload |
| 4. Intervals | `$__interval` and `$__rate_interval` for browser-equivalent intervals, a raw 300 ms, a query Min step, an unrounded interval | 5-minute panel: `[5s]` and no points, `[20s]` with data; 1m5s and 10m5s on long ranges; raw 300 ms `[200ms]`; unrounded 86,400 ms `[1m31.4s]`, rejected by Prometheus |
| 5. Sprawl | three copies through the API; versions; Grafana's dashboard count metric | six dashboards with the original's tags; version 3 after three saves; the count metric stayed 4 while the real count went 3 to 6 |
| 6. App-platform API | `/apis/dashboard.grafana.app/` and the provisioned dashboard through v1beta1 and v2 | versions v0alpha1 to v2, preferred v2; the same dashboard served by all three APIs |

What the earlier runs taught:

- **Run 1** failed two checks on the script: a wait on Grafana's health parsed a multi-line response wrongly,
  a check split on `|` characters that also appear in the resolved queries, and it expected
  `grafana_stat_totals_dashboard` to change within 15 s. An unrounded `intervalMs` produced queries Prometheus
  rejected, which is now a deliberate row.
- **Run 2** waited 240 s for the count metric, which still did not change; Grafana's source shows it is
  recomputed every 30 minutes by default.
- **Run 3** passed 5 of 5, and an independent review followed. It found that the lab's headline interval case
  (a raw 300 ms, giving `[200ms]`) is not what a browser sends, since the browser never goes below the data
  source's scrape interval; that the tag result was true by construction; that the bind-mount result is
  specific to Docker Desktop with WSL 2; and that the app-platform claim had no measurement. The lab now leads
  with browser-equivalent intervals, counts Grafana's own plugin requests and the variable request, tries the
  reload API, checks the log for watcher errors, queries the app-platform API, publishes ports on 127.0.0.1
  only, and the generator adds units, thresholds, links and a real saturation signal.
- **Run 4** passed 6 of 6 with those changes; runs 5 and 6 are the final runs.

## Part G10: alert design and on-call (`run-g10.sh`, runs 6 and 7)

**Status: tested.** `run-g10.sh` (8 checks) passed 8/8 on runs 6 and 7 on 2026-11-25
(Prometheus v3.16.0, Alertmanager v0.35.0 with its `amtool`, clustering off). **Time:** about 12 minutes. Needs the G3 exporter
image (`run-g3.sh` once), whose series and flag the script switches on and off. Prometheus on `127.0.0.1:9099`
(scrape and rule evaluation every 2 s), Alertmanager on `127.0.0.1:19093`, the webhook receiver
`alerting/hook.py` on `127.0.0.1:19000` (it keeps every notification in memory and serves them as JSON lines at
`/notes`, gives the lab its clock at `/now`, and drives the flapping stimulus from inside the network at `/flap`),
the exporter on `127.0.0.1:18083`; a network `g10-net`; all removed at the end (`KEEP=1` keeps them, with
Prometheus stopped by section 6). `alerting/notes.py` analyses the log. The work folder keeps the configuration,
`notifications.jsonl` and `load.txt`. Times are measured from the alerts' `startsAt`. Alertmanager's timers are short
so the lab finishes (group_wait 5s, group_interval 10s, repeat_interval 1m).

| Section | What it does | Measured (runs 6 and 7) |
|---|---|---|
| 0. Routing | `amtool check-config` and `amtool config routes test` for four label sets | each to one receiver; `Flappy` (severity page) to `flap`, the first matching route |
| 1. Grouping | 50 instance alerts grouped by `[alertname, service]`, then by `[alertname, id]` | 1 notification with 50 alerts, 5.0 s after they started; resolved as 1; per instance 50 |
| 2. Timers | 10 alerts, 40 more as soon as the first notification arrives, then nothing | notifications at 5, 15 and 75 s, with 10, 50 and 50 alerts |
| 3. Inhibition | 150 series: a service page and 50 instance tickets; inhibit page -> ticket, `equal: [service]` | 1 page, 0 tickets; 50 alerts `suppressed`, 50 inhibited, 0 silenced |
| 4. Silence | a silence on `alertname=InstanceProblem` through the API, removed after the alerts resolved | 0 notifications, firing or resolved; 50 alerts `suppressed`, 0 inhibited, 50 silenced |
| 5. Flapping | the flag on 6 s and off 6 s, five times, driven from the receiver container; three rules; Prometheus's `ALERTS` against the notifications | no `for`: 5 firings in Prometheus, 2 firing and 2 resolved notifications; `for: 10s`: none; `keep_firing_for: 30s`: 1 firing of 84 s, 2 firing and 1 resolved notifications |
| 6. Dead man's switch | an always-firing Watchdog; Prometheus stopped | 2 Watchdog notifications in 30 s; after the stop 17 to 19 more; end time 201 s after the stop, resolved 205 to 206 s after |
| 7. Load report | notifications, episodes and short episodes per alert from the receiver's log, against Alertmanager's counter | 170 to 174 notifications in both, no failures; the report saw 4 of `Flappy`'s 5 episodes |

What the earlier runs taught:

- **Run 1** failed 5 of 6: the receiver wrote its log to a bind-mounted file, which the script on the Windows
  side read half-written (empty or partial JSON). The receiver now keeps notifications in memory and serves
  them over HTTP.
- **Run 2** failed 2 of 6: the silence request had no `Content-Type` header, so no silence was created; and
  `keep_firing_for` produced two firing notifications, the second a repeat because the held alert outlived the
  1 min repeat_interval, which the check now allows.
- **Run 3** passed 5 of 6: the timers check read the receiver 75 s after the start, before the repeat came (due
  about 80 s after, on a group_interval tick); the wait is now 100 s. The routing test and the load report were
  added after it.
- **Run 4** passed 8 of 8, and an independent review followed. Reading the receiver's log, it found that the
  flapping stimulus was not what the lab said: each switch was a Windows process and an HTTP call, so the
  condition was on about 8 s in every 16 to 18 s, long enough for every flap to open a new group, which made
  five flaps look like five pages; that times were measured from the script's clock rather than the alerts' start;
  that the inhibition and silence checks passed whatever muted the alerts; that the silence was removed before
  the alerts resolved; and that Alertmanager ran in its default cluster mode, which delays the first
  notifications. The stimulus now runs inside the receiver container against fixed deadlines and is checked
  against Prometheus's `ALERTS` series; times come from the alerts' `startsAt` and the receiver's clock; the
  checks read `inhibitedBy` and `silencedBy`; clustering is off; and the script checks that its containers
  started and that reloads succeeded.
- **Run 5** passed 7 of 8: the repeat came 60 s after the previous notification, where run 4 had shown 70 s; the
  repeat is checked only at ticks and the boundary tick falls either side of it (Watchdog gaps in the same run
  were 10 and 15 s), so the check now accepts both.
- **Runs 6 and 7** are the final runs. After the G11 review found a lock check that used `ps -o` (not supported by Git Bash's `ps`), the lock now uses `kill -0`, leftovers are checked before the cleanup trap is set, and the Prometheus readiness check can fail; **run 8** passed 8 of 8 with those changes.

## Part G11: an incident drill (`run-g11.sh`, runs 5 and 6)

**Status: tested.** `run-g11.sh` (6 checks) passed 6/6 on runs 5 and 6 on 2026-11-25
(Prometheus v3.16.0, Alertmanager v0.35.0 with clustering off, Python 3.14.10 containers). **Time:** about 10
minutes. The checkout service `incident/app.py` on `127.0.0.1:18091`, its client `incident/client.py` (`RATE`
requests a second, every result recorded) on `127.0.0.1:19101`, Prometheus on `127.0.0.1:9096` (run-g4.sh uses the
same port), Alertmanager on `127.0.0.1:19094`, the G10 receiver `alerting/hook.py` on `127.0.0.1:19002`; a network
`g11-net`; all removed at the end (`KEEP=1` keeps them). `incident/drill.py` is the scripted responder: it waits for
a clean start, injects the fault, waits for the page, acknowledges after `ACK` seconds, follows the runbook (roll
back a recent deploy, verify; turn off non-critical features, verify; each verification waits up to `VERIFY`
seconds and needs traffic flowing), and writes `drill-X.json`, `timeline-X.txt` and a postmortem draft
`postmortem-X.md` for each scenario into the work folder. Parameters (environment): `RATE` 20, `ACK` 20, `VERIFY`
20, `READ` 10. Prometheus times come from raw samples with their own timestamps.

| Section | What it does | Measured (runs 5 and 6) |
|---|---|---|
| 0. Steady state | 75 s of healthy traffic so the 1 m window is full; a check | 20 requests a second, none failed, error ratio 0 |
| 1. Scenario A | a bad deploy (one request in three fails) | page 31.6 to 32.0 s after the fault; the rollback (built to work) verified; 346 to 348 failed requests |
| 2. Scenario B | a harmless deploy, then 40 s later a failing dependency (one in two fails) | page 22.8 to 23.0 s after the fault; the rollback (built not to help) failed verification, the feature flag worked; 635 failed, 203 to 204 of them during the wrong step |
| 3. Scenario C | the same fault; the responder reads the latest error message for `READ` s first | straight to the feature flag; 526 to 531 failed |
| 4. Checks | steady state; detection against the computed window crossing and group_wait; A's rollback and its verification latency; impact in two records for A, B and C; B's cost against the arithmetic; C's saving against `VERIFY` minus `READ` | |

What the earlier runs taught:

- **Run 1** passed 4 of 4 but showed three problems: the steady-state query sent a time in scientific notation and
  returned nothing; the error-ratio rules had no value while nothing failed (now `or vector(0)`); and scenario B's
  45 s verification limit was arbitrary. Scenario C was added to compare a responder who reads the evidence first.
- **Run 2** passed 5 of 5; scenario C's evidence count included scenario B's errors (the service's counts are
  cumulative), so the drill now subtracts a snapshot taken before each fault. **Run 3** passed 5 of 5.
- An independent review followed. It found that the lock check used `ps -o`, which Git Bash's `ps` does not
  support, so a second run could remove the first run's lock and then its containers (G10's script had the same
  code, now fixed too); that Prometheus times were read on a 1 s query grid, which made firing-to-page look shorter
  than group_wait; that the failure counter's series appeared only with the first error, which made `increase()`
  undercount scenario A; that verification counted "no data" as success; that the Prometheus readiness check could
  not fail; and, most of all, that the costs of B's wrong step and C's saving are the lab's own parameters times the
  error rate, presented as findings. The lab now uses `kill -0` and checks leftovers before it takes ownership,
  reads raw samples, exports the counter from 0, needs traffic to verify, waits for a clean start before each
  scenario, exposes `VERIFY`, `READ` and `RATE`, computes the error budget from the measured rate, and checks
  detection and the costs against the arithmetic. **Run 4** passed 6 of 6.
- **Runs 5 and 6** are the final runs.

## Part G5: remote write to Mimir and VictoriaMetrics (`run-g5.sh`)

**Status: tested.** Runs 1 to 3 passed on 2026-12-03; runs 2 and 3 are of the final script (run 1 computed queue lag
from the queue's own timestamp, which stays flat while the queue is blocked; fixed).

```bash
bash labs/14-slo-burn-rate/run-g5.sh   # about 6 minutes; Docker only; KEEP=1 keeps the containers
```

`g5/exporter.py` serves a configurable number of series; `g5/prometheus.yml` scrapes two exporters and has three
`remote_write` blocks (Mimir tenant `big`, Mimir tenant `small`, VictoriaMetrics); `g5/mimir.yaml` runs Mimir 3.2.6 in
monolithic mode with filesystem storage, and `g5/runtime.yaml` limits tenant `small` to 300 series. The script pushes
`small` over its limit, then stops Mimir for 140 s and checks the outage window afterwards.

## Part G9: eBPF auto-instrumentation with OBI (`run-g9.sh`)

**Status: tested.** Runs 4 and 5 passed on 2026-12-05 (runs 1 to 3 exposed lab bugs: a zombie process blocked the
removal of the privileged OBI container until it ran with `--init`, a shell loop in the shell-less Fortio image, and
an empty `grep` under `pipefail`).

```bash
bash labs/14-slo-burn-rate/run-g9.sh   # about 6 minutes; Docker only; KEEP=1 keeps the containers
```

`g9/app.py` serves HTTP on 8080 and HTTPS on 8443 (a throwaway self-signed certificate in `out/g9tls`) with no
telemetry code. OBI v1.0.0 runs privileged in the host PID namespace with `OTEL_EBPF_OPEN_PORT=8080,8443` and a
Prometheus endpoint; Fortio sends the traffic. The script compares OBI's request counts with Fortio's, sends 300
distinct paths, and measures latency with OBI running and removed.
