# G6 Grafana and dashboard design

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-24
**Prerequisites:** [G3](03-prometheus-internals.md) and [G4](04-promql.md) (series, `rate`, histograms).
Alerting from dashboards is G10; logs and traces in Grafana are G7 and G8.

**Progress**

- [ ] I can say what goes on a service's first dashboard, using RED, USE or the golden signals
- [ ] I can provision dashboards and data sources as code, and explain what that prevents
- [ ] I can predict the query load a dashboard puts on Prometheus
- [ ] I can explain `$__interval` and `$__rate_interval`, and why `rate()` panels go blank
- [ ] I can describe how to stop dashboard sprawl
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Every team has dashboards; few have dashboards that answer a question during an incident. The interview
questions are "what goes on a service's first dashboard?" and "how do you stop dashboard sprawl?", and the
practical ones behind them are how dashboards are versioned and reviewed, why a panel is empty at one zoom
level and fine at another, and why Prometheus slows down when everyone opens the same dashboard. The lab
generates RED dashboards from code, provisions them into Grafana 13.3.1 from files, and measures change
propagation, query load, interval resolution and the raw material of sprawl.

## Mental model

```text
 question first:  "is the service healthy for users?" -> RED per service (rate, errors, duration)
                  "is the machine/resource the bottleneck?" -> USE per resource (utilisation, saturation, errors)
                  golden signals = latency, traffic, errors, saturation
 layout:          top row answers the question (SLO, error ratio, latency); below it, drill-down; links to logs/traces
 as code:         generator (Python, Jsonnet, SDK) -> JSON in Git -> review -> provisioned read-only into Grafana
 load:            every panel target = 1 query per refresh per open browser; Grafana OSS does not cache them
 intervals:       $__interval = step (range / max data points, rounded, >= min interval)
                  $__rate_interval = max($__interval + scrape interval, 4 x scrape interval): use it in rate()
 sprawl:          copies and one-offs; fix with variables, ownership (folders), generation, review and deletion
```

## How it actually works

### The lab

The lab script ([lab page](../labs/slo-burn-rate.md), `run-g6.sh` in `labs/14-slo-burn-rate`) runs
Prometheus v3.16.0 (scraping itself and Grafana every 5 s, with the query log on) and Grafana v13.3.1 on a
Docker network. A generator, `grafana/gen_dash.py`, writes a RED dashboard for Prometheus's own HTTP API (the
service it has request and latency metrics for): requests per second by handler, the 5xx ratio, latency
p50, p90 and p99 from the histogram, a saturation panel and a stat, with a `handler` variable. Grafana
provisions the data source and four copies of the dashboard from files through three providers. Everything is
driven through the HTTP API with standard-library Python (`grafq.py`); no browser is involved, so where the
browser would compute a value (the query interval), the lab passes the value a panel would send. Figures are
from run 3, which passed 5 of 5 checks each; runs 1 to 2 were of earlier versions (the lab page lists what they taught).

### What goes on a service's first dashboard (documentation and practice)

Three named methods give the first dashboard its rows:

- **RED** (Tom Wilkie): for each service, the **r**ate of requests, the **e**rrors, and the **d**uration
  (latency distribution). It describes what users experience, which makes it the natural dashboard for
  symptoms and for the alerts that link to it.
- **USE** (Brendan Gregg): for each resource (CPU, memory, disk, network, connection pools), its
  **u**tilisation, **s**aturation (queued work) and **e**rrors. It describes how the machines are doing, and
  finds the bottleneck once RED has shown a problem.
- **The four golden signals** (Google's SRE book): latency, traffic, errors and saturation, RED plus
  saturation.

The Grafana best-practices guide sums up the split as USE for machines and RED for users, and recommends
alerting on symptoms, so on RED. A good first service dashboard therefore has, from the top: the SLO status
and error budget (G1), the RED panels for the service as a whole, the same broken down by endpoint or
dependency through a variable, one or two saturation panels for the resource most likely to run out, and
links to logs, traces and the runbook. Each panel has a title that states the question, a unit, and a
description; thresholds carry meaning (good and bad), and axes are normalised (per cent of cores, not raw
CPU seconds) so that panels can be compared.

The lab's generated dashboard follows that shape. Its latency panel uses `histogram_quantile` over rates
summed `by (le)`, with all the caveats from G4, and every `rate()` uses `$__rate_interval`:

```promql
sum by (handler) (rate(prometheus_http_requests_total{job="prometheus", handler=~"$handler"}[$__rate_interval]))
sum(rate(prometheus_http_requests_total{job="prometheus", handler=~"$handler", code=~"5.."}[$__rate_interval]))
  / sum(rate(prometheus_http_requests_total{job="prometheus", handler=~"$handler"}[$__rate_interval]))
histogram_quantile(0.99, sum by (le) (rate(prometheus_http_request_duration_seconds_bucket{job="prometheus", handler=~"$handler"}[$__rate_interval])))
```

### Dashboards and data sources as code (measured)

Grafana reads provisioning files at start-up: data sources from `provisioning/datasources/`, and dashboard
*providers* from `provisioning/dashboards/`, each pointing at a directory of dashboard JSON. The lab used:

| Provider | Settings | Path |
|---|---|---|
| `poll` | `updateIntervalSeconds: 15`, `allowUiUpdates: false`, `disableDeletion: false`, `foldersFromFilesStructure: true` | bind mount from the host, subfolders `team-sre/` and `team-app/` |
| `watch-bind` | `updateIntervalSeconds: 5`, folder "Watched bind mount" | bind mount from the host |
| `watch-local` | `updateIntervalSeconds: 5`, folder "Watched container fs" | inside the container |

Measured:

| Test | Result |
|---|---|
| Dashboards provisioned | all four, in folders `team-sre`, `team-app` (from the directory tree) and the two named folders |
| `meta.provisioned` of the SRE dashboard | `true`, with `provisionedExternalId` `team-sre/red-prometheus.json` |
| Saving it through `POST /api/dashboards/db` | HTTP 400, `Cannot save provisioned dashboard`; title unchanged |
| Title changed in the file on the host, polling provider | visible after 9.6 s |
| Title changed on the host, watching provider, through the bind mount | **not seen within 60 s** |
| Title changed inside the container, watching provider | visible after 5.2 s |
| File of the app-team copy deleted (`disableDeletion: false`) | dashboard gone after 9.1 s |

That is dashboards as code working as designed: the JSON in Git is the source of truth, Grafana refuses edits
it would otherwise silently lose, and changes arrive by changing files. The Grafana documentation explains the
watch result: at 10 seconds or less Grafana relies on filesystem events, which may not cross Docker bind
mounts or network filesystems, and above 10 seconds it polls. On this Docker Desktop setup the bind-mount
events never arrived, so a provider that "watches" would have silently stopped updating; **set
`updateIntervalSeconds` above 10 when the files arrive through a mount**, or deploy them some other way. In
Kubernetes the usual pattern is the same files from ConfigMaps (often collected by a sidecar), from a
Grafana operator, or through Terraform's Grafana provider. Grafana 13.3.1 also served the newer
app-platform API (`/apis/dashboard.grafana.app/`, versions up to v2) alongside the classic
`/api/dashboards/db`; both accepted dashboards in the lab's probe.

Generating the JSON matters as much as storing it. The lab's generator takes a service's parameters and
emits the same RED layout every time; the Grafana best-practices guide lists generation with libraries such
as grafonnet (Jsonnet) and grafanalib (Python) under its highest maturity level, and Grafana also publishes a
Foundation SDK for typed dashboard code. A reviewer then reads a diff of a few lines instead of a JSON blob.

### What one dashboard costs Prometheus (measured)

The lab loaded the RED dashboard the way the browser does, one `/api/ds/query` request per panel with all of
that panel's queries (the variable set to "All"), and counted the Prometheus query log:

| Load (last hour, 5 panels, 8 queries) | Prometheus query log entries |
|---|---|
| First load | 8 |
| The same load again, same time range | 8 more |

Every panel query became one Prometheus range query, each time: Grafana OSS did not cache them (query
caching is a Grafana Enterprise and Cloud feature, per Grafana's documentation). Each query was cheap here
(under 2 ms on a small Prometheus), but the arithmetic scales with people (computed): 10 viewers with
the dashboard's 30-second refresh cause 10 × 8 × 120 = 9,600 queries an hour; at a 5-second refresh, 57,600.
During an incident, when fifty people open the same dashboard with a short range and a fast refresh, that is
the load Prometheus sees on top of rule evaluation. The defences are dashboards with fewer, aggregated
queries; recording rules for expensive expressions (G2, G4); sensible default refresh intervals (Grafana's
`min_refresh_interval` server setting enforces a floor, 5 s by default); query limits in Prometheus; and, at scale, a
caching query frontend (Thanos, Mimir; G5).

### Why `rate()` panels go blank: `$__interval` and `$__rate_interval` (measured)

`$__interval` is the panel's step, derived from the time range and the number of data points (the panel's
width), rounded and never below the data source's or panel's minimum interval. `$__rate_interval` is defined
in Grafana's announcement as max(`$__interval` + scrape interval, 4 × scrape interval), where the scrape
interval is the panel's minimum step if set, otherwise the data source's scrape interval (5 s in the lab).
Resolved by Grafana's backend:

| Time range | `intervalMs` sent | Minimum interval | Step | `$__interval` | `rate()` over it | `$__rate_interval` | `rate()` over it |
|---|---|---|---|---|---|---|---|
| 5 minutes | 300 ms | none | 200ms | `[200ms]` | no points | `[20s]` | 481 points |
| 5 minutes | 300 ms | 5s | 5s | `[5s]` | no points | `[20s]` | 20 points |
| 1 hour | 5,000 ms | none | 5s | `[5s]` | no points | `[20s]` | 20 points |
| 24 hours | 60,000 ms | none | 1m0s | `[1m]` | n/a (minutes of data) | `[1m5s]` | n/a (minutes of data) |
| 7 days | 600,000 ms | none | 10m0s | `[10m]` | n/a (minutes of data) | `[10m5s]` | n/a (minutes of data) |
| 24 hours | 86,400 ms | none | 1m0s | `[1m]` | n/a (minutes of data) | `[1m31.4s]` | error: rejected by Prometheus |

On a five-minute panel the step became 200 ms, `rate(...[200ms])` held at most one 5-second sample per window
and returned **no points at all**; even with the 5 s minimum interval, `[5s]` held one sample (ranges are
left-open, G4) and stayed empty. `$__rate_interval` resolved to 20 s, four scrapes, and returned data; on long
ranges it became the step plus one scrape interval (1m5s, 10m5s), so no samples fall between windows (the lab's
Prometheus held only minutes of data, so points on the long ranges are not meaningful). Use `$__rate_interval` in every `rate()` and `increase()` in a dashboard, and set the data
source's scrape interval to the real one.

One more behaviour, relevant to scripts and tools that call the query API directly (measured): with an
unrounded `intervalMs` of 86,400 ms, Grafana built `[1m31.4s]`, which Prometheus rejected with a parse error
(PromQL durations have no fractional seconds). The browser rounds the interval first, so dashboards do not hit
this; a script that passes raw values can.

### Sprawl: what it looks like and how to stop it (measured and documentation)

Sprawl is the uncontrolled growth of dashboards: copies made to change "one thing", one-off investigations
that are never deleted, and no owner. In the lab, three copies made through the API (as a person would
with "Save as") brought the instance to six dashboards, **all carrying the original's `generated` tag**, so a
tag search now returned the copies as well; each copy kept its own history (three saves made version 3). The
`grafana_stat_totals_dashboard` metric that Grafana exposes read 4 before the copies and still 4 a minute
after, although one dashboard had been deleted and three added: it is refreshed on Grafana's own schedule, so
it suits trends, not live counts; the search API gives the current list.

The Grafana best-practices guide describes a maturity model and the controls that move a team up it:

- **Variables instead of copies:** one dashboard with `$service`, `$cluster` or even `$datasource` variables,
  and links with URL parameters, instead of a copy per service or environment.
- **Ownership:** a folder per team, with permissions; dashboards that nobody owns get deleted.
- **As code and reviewed:** generated, in Git, provisioned read-only (`allowUiUpdates: false`), so that the
  production Grafana is not where people experiment; a separate instance or a `TEST:` prefix for that.
- **Directed browsing:** alerts link to dashboards, dashboards link to each other and to logs and traces, and
  a dashboard of dashboards lists the approved ones.
- **Regular review:** usage data (Grafana Enterprise has usage insights; otherwise access logs or the search
  API) to find and remove dashboards no one opens; when copying is unavoidable, rename and drop the tags.

## Hands-on

```bash
bash labs/14-slo-burn-rate/run-g6.sh          # about 3 to 4 minutes; needs Docker and Python
KEEP=1 bash labs/14-slo-burn-rate/run-g6.sh   # keep Grafana on http://localhost:13001 (user admin, password in the work folder's grafana-admin.txt) and Prometheus on :9098
```

What the lab used:

```text
python grafana/gen_dash.py out.json red-sre "RED: Prometheus API (SRE)" red generated sre
provisioning/datasources/prom.yml, provisioning/dashboards/providers.yml
GET  /api/search?type=dash-db, /api/dashboards/uid/<uid>, /api/folders, /api/dashboards/uid/<uid>/versions
POST /api/dashboards/db, /api/ds/query
Prometheus: global.query_log_file, then counted lines
```

Break-it exercises (predict first):

1. Set `allowUiUpdates: true` on the `poll` provider, save a change through the API, then edit the file. Which
   version wins?
2. Change the generator to use `[5m]` instead of `$__rate_interval`, and query a 30-minute range at 1,000
   points. What does the panel show at the start of the range?
3. Add a `$datasource` variable to the dashboard. How many copies does that replace in a multi-cluster setup?
4. Set the data source's `timeInterval` to 30s while Prometheus still scrapes every 5 s. What does
   `$__rate_interval` become, and what is lost?
5. Load the dashboard ten times in a loop with a 5-minute range. How many queries reach Prometheus?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| `rate()` panel empty when zoomed in, fine zoomed out | `[$__interval]` or a fixed range shorter than two scrapes | Query inspector shows `[200ms]` or `[5s]` | `$__rate_interval`; correct scrape interval on the data source |
| File changes to dashboards never show up | Watch mode (`updateIntervalSeconds` of 10 or less) on a mount that drops events | Edit on disk, no change in Grafana | `updateIntervalSeconds` above 10 (polling) |
| "Cannot save provisioned dashboard" | `allowUiUpdates: false` on a provisioned dashboard | The dashboard's provisioning metadata | Change the source in Git; or export and send a pull request |
| UI edits lost after a restart or deploy | `allowUiUpdates: true`, then the file overwrote the database copy | Version history | Make Git the only source; read-only provisioning |
| Prometheus slow during incidents | Many viewers, short refresh, many panel queries, no cache | Query log or `prometheus_http_requests_total{handler="/api/v1/query_range"}` | Fewer and recorded queries, refresh floor, caching frontend |
| Tag searches return the wrong dashboards | Copies kept the original tags | Search by tag | Rename copies, drop tags; delete copies |
| Dozens of near-identical dashboards | Copies per service or environment | Search titles | Variables, links with URL parameters, generation |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Hand-built dashboards in the UI | Fast to start | Drift, sprawl, no review |
| Exported JSON in Git, provisioned | Versioned, reviewable, reproducible | JSON diffs are hard to read |
| Generated (Jsonnet, Python, Foundation SDK) | Consistency, small diffs, reuse | A build step and a library to learn |
| Terraform Grafana provider or an operator | Same lifecycle as other infrastructure | Another state to manage |
| Read-only provisioning | No silent drift | Experiments need another instance |
| Fast refresh (5 s) | Feels live | Query load multiplies by viewers |
| One dashboard with variables | Less sprawl | Variables can hide that a view is unusual |

## Production concerns

- **Treat dashboards as code:** generated, reviewed, provisioned read-only, with owners in folders.
- **Data source settings:** the real scrape interval as `timeInterval`, POST for long queries, timeouts.
- **Protect the backend:** a minimum refresh interval, recording rules behind heavy panels, query limits,
  and a caching frontend at scale.
- **Link everything:** alerts to dashboards, dashboards to runbooks, logs and traces (G7, G8), and the SLO
  dashboard at the top.
- **Review regularly:** delete dashboards nobody opens, merge copies into variables.

## Common misconceptions

- **"More panels make a better dashboard."** Every panel is queries per viewer per refresh; in the lab one
  dashboard was eight queries per load, uncached.
- **"`$__interval` is the right range for `rate()`."** It resolved to 200 ms on a five-minute panel and the
  panel was empty.
- **"Watching for file changes is instant."** Through the bind mount it never saw a change; polling did.
- **"Provisioned dashboards can still be fixed in the UI."** Saving was refused (HTTP 400) with
  `allowUiUpdates: false`.
- **"Grafana's dashboard count metric is live."** It stayed at 4 while the real count went to 6.

## Interview section

### Say it out loud (about 60 seconds)

> A service's first dashboard answers "is it healthy for users?": the SLO and error budget at the top, then
> RED, request rate, error ratio and latency percentiles from histograms, then the same split by endpoint or
> dependency through variables, a saturation panel for whatever runs out first, and links to logs, traces and
> the runbook. USE, utilisation, saturation and errors per resource, is for finding the bottleneck afterwards.
> I keep dashboards as code: generated from a template, reviewed in Git and provisioned read-only, so in a lab
> Grafana refused to save a provisioned dashboard and picked up file changes by polling within seconds,
> while a file watch through a Docker bind mount never fired. Every panel query hits Prometheus for every
> viewer on every refresh, and Grafana OSS did not cache them, so I keep dashboards lean, use recording rules,
> and set a refresh floor. Every rate uses `$__rate_interval`, because `$__interval` resolved to 200 ms on a
> short range and the panel went blank. Sprawl I fight with variables instead of copies, team folders, review
> and deletion.

### Fundamental

**Q1. What goes on a service's first dashboard?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Dashboards that answer questions, not metric dumps.

**Strong answer.** It should answer one question first: are users being served well? So at the top the SLO
and remaining error budget; then RED: requests per second, the error ratio, and latency as p50/p90/p99 from
a histogram (summed `by (le)` before the quantile, G4); then the same broken down by endpoint, method or
dependency through variables; then saturation for the resource most likely to run out (connection pool,
CPU throttling, queue depth); and links to logs, traces, the runbook and the dependencies' dashboards. Each
panel has a clear title, a unit, a description and meaningful thresholds. USE dashboards per resource sit one
level down, for finding the cause.

**Follow-ups.** *Why not CPU first?* Users do not feel CPU; it is a cause, found after RED shows a symptom.
*Averages?* Not for latency; percentiles or the share under a threshold.

</details>

**Q2. Why do `rate()` panels sometimes go blank when you zoom in?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Grafana's interval variables and PromQL ranges.

**Strong answer.** The panel's step, `$__interval`, shrinks with the time range. If the query uses
`rate(x[$__interval])`, the range can be shorter than two scrapes: in a lab with a 5 s scrape interval, a
five-minute panel resolved it to 200 ms, and even with a 5 s minimum the `[5s]` window held one sample (ranges
are left-open), so `rate()` returned nothing. `$__rate_interval` is max(`$__interval` + scrape interval, 4 ×
scrape interval); it resolved to 20 s there and returned data, and to the step plus one scrape interval on
long ranges. So: `$__rate_interval` everywhere, and the data source's scrape interval set correctly.

**Follow-ups.** *Fixed `[5m]`?* Fine for alerts; on dashboards it smooths short ranges and can skip samples
between steps on long ones. *What if the scrape interval setting is wrong?* `$__rate_interval` is computed
from it, so too small a value brings the empty panels back.

</details>

### Senior

**Q3. How do you manage dashboards for 50 teams so they stay correct?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Dashboards as code and operational discipline.

**Strong answer.** Dashboards are code: generated from a shared library (Jsonnet, Python or the Foundation
SDK) so every service gets the same RED layout from a few parameters, stored in Git, reviewed like any other
change, and provisioned into Grafana read-only, with a folder per team. In a lab, a provisioned dashboard
could not be saved through the API (HTTP 400), so nobody's UI edit is silently overwritten, and a file change
reached Grafana by polling within seconds; a watch-based provider on a Docker bind mount never saw the change,
so polling is the safe setting for mounted files. Data sources are provisioned too. Experiments happen on a
separate instance. The same pipeline can run a linter over the JSON, for example to reject `rate()` without
`$__rate_interval`.

**Follow-ups.** *Kubernetes?* ConfigMaps collected by a sidecar, an operator, or the Terraform provider.
*Teams that want to click?* A sandbox instance and an export-to-pull-request path.

</details>

**Q4. Prometheus gets slow every time there is an incident. What could the dashboards have to do with it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Query load from dashboards.

**Strong answer.** Every panel query is a Prometheus query per viewer per refresh. In a lab one RED dashboard
sent eight range queries per load, and loading it again sent all eight again: Grafana OSS did not cache them.
Ten people with a 30-second refresh is 9,600 queries an hour from one dashboard (computed); in an incident
fifty people open it with short ranges and fast refresh. I would look at the query log or the query-range
request rate, then cut the cost: recording rules for heavy expressions, fewer and more aggregated panels,
a minimum refresh interval, query limits, and at scale a caching query frontend.

**Follow-ups.** *Which panels are worst?* Unaggregated selectors over high-cardinality metrics, long ranges
with small steps, regexes over all values of a variable. *Alerting?* It runs as rules, not dashboards, and
should not depend on anyone looking.

</details>

### Staff

**Q5. Your company has 4,000 dashboards and nobody can find anything. What do you do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Sprawl, ownership and change management.

**Strong answer.** Measure first: list dashboards with the search API (the built-in count metric is refreshed
on Grafana's own schedule, so not a live count), group by folder and owner, and find usage from Enterprise
usage insights or access logs. Then set the target state: a small set of generated, owned dashboards per
service (SLO and RED on top, drill-downs below), a dashboard of dashboards linked from alerts, and variables
instead of per-environment copies, since copies multiply and, as a lab showed, carry the original's tags into
every search. Move teams over by generating their standard dashboards for them, freeze ad-hoc creation in
production (read-only provisioning, a sandbox for experiments), announce a deletion date for unowned and
unused dashboards, and keep a quarterly review. Track the count and the time-to-find as outcomes.

**Follow-ups.** *Resistance?* Generated dashboards that are better than the copies they replace. *What do you
never delete?* Anything linked from an alert or runbook, until the link moves.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Methods | RED per service (rate, errors, duration); USE per resource (utilisation, saturation, errors); golden signals add saturation to RED |
| First dashboard | SLO and budget, RED, breakdown by variable, saturation, links to logs, traces, runbook |
| Provisioning (measured) | saving a provisioned dashboard: HTTP 400 "Cannot save provisioned dashboard"; folders from the file tree |
| File changes (measured) | polling (`updateIntervalSeconds` 15) 9.6 s; watch through a bind mount never; watch inside the container 5.2 s |
| Load (measured) | 8 Prometheus queries per load of a 5-panel dashboard, every load (no cache in OSS) |
| Load (computed) | viewers × queries × refreshes per hour: 10 × 8 × 120 = 9,600 at a 30 s refresh |
| Intervals (measured) | 5-minute panel: `$__interval` 200 ms, `rate()` empty; `$__rate_interval` 20 s |
| `$__rate_interval` | max(`$__interval` + scrape interval, 4 × scrape interval) |
| Sprawl | variables not copies; owners and folders; generated, reviewed, read-only; review and delete |

## Self-check

<details markdown="1"><summary>1. Why did the bind-mount watch provider never see the file change?</summary>

With `updateIntervalSeconds` of 10 or less Grafana relies on filesystem events, and the edits made on the
host did not produce events inside the container through the Docker Desktop bind mount. The polling provider
read the files every 15 s and saw the change.

</details>

<details markdown="1"><summary>2. Why did the five-minute rate() panel with $__interval return no points?</summary>

The step was 200 ms, so each `rate(...[200ms])` window held at most one sample of a series scraped every
5 s, and `rate` needs two. With a 5 s minimum interval the left-open `[5s]` window still held one.

</details>

<details markdown="1"><summary>3. How many Prometheus queries do 20 viewers cause in an hour on an 8-query dashboard with a 1-minute refresh?</summary>

20 × 8 × 60 = 9,600, since Grafana OSS does not cache panel queries.

</details>

<details markdown="1"><summary>4. What does $__rate_interval resolve to with a 5 s scrape interval on a 24-hour panel with a 1-minute step?</summary>

max(1m + 5s, 4 × 5s) = 1m5s, as measured.

</details>

<details markdown="1"><summary>5. Why are copied dashboards worse than a dashboard with a variable?</summary>

They miss later fixes to the original, multiply the number of dashboards to search, and, as in the lab, keep
the original's tags, so tag searches return them as false matches.

</details>

## Sources

- Grafana documentation: provisioning (data sources, dashboard providers, `updateIntervalSeconds` and file
  watching, `allowUiUpdates`, `disableDeletion`, `foldersFromFilesStructure`); dashboard best practices
  (RED, USE, golden signals, maturity model, sprawl); Prometheus data source template variables and query
  editor. <https://grafana.com/docs/grafana/latest/administration/provisioning/>,
  <https://grafana.com/docs/grafana/latest/visualizations/dashboards/build-dashboards/best-practices/>,
  <https://grafana.com/docs/grafana/latest/datasources/prometheus/template-variables/>
- Grafana blog, "New in Grafana 7.2: $__rate_interval for Prometheus rate queries that just work" (2020).
  <https://grafana.com/blog/2020/09/28/new-in-grafana-7.2-__rate_interval-for-prometheus-rate-queries-that-just-work/>
- Tom Wilkie, "The RED method: how to instrument your services" (Grafana blog, 2018).
  <https://grafana.com/blog/2018/08/02/the-red-method-how-to-instrument-your-services/>
- Brendan Gregg, "The USE Method". <https://www.brendangregg.com/usemethod.html>
- Google, *Site Reliability Engineering* (2016), chapter "Monitoring Distributed Systems" (the four golden
  signals). <https://sre.google/sre-book/monitoring-distributed-systems/>
- Grafana Foundation SDK. <https://github.com/grafana/grafana-foundation-sdk>
