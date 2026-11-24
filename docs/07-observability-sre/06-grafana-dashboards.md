# G6 Grafana and dashboard design

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-11-24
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
propagation, query load, interval resolution, copies and the newer dashboard API.

## Mental model

```text
 question first:  "is the service healthy for users?" -> RED per service (rate, errors, duration)
                  "is a resource the bottleneck?"      -> USE per resource (utilisation, saturation, errors)
                  golden signals = latency, traffic, errors, saturation
 layout:          top row answers the question (SLO, error ratio, latency); below it, drill-down; links to logs/traces
 as code:         generator (Python, Jsonnet, SDK) -> JSON in Git -> review -> provisioned read-only into Grafana
 load:            every panel in view = 1 request per refresh per open browser, 1 Prometheus query per target,
                  plus variable queries; the OSS backend forwards them all
 intervals:       $__interval = step (range / data points, rounded, >= the data source's scrape interval)
                  $__rate_interval = max(interval + scrape interval, 4 x scrape interval): use it in rate()
 sprawl:          copies and one-offs; fix with variables, ownership, generation, review and deletion
```

## How it actually works

### The lab

The lab script ([lab page](../labs/slo-burn-rate.md), `run-g6.sh` in `labs/14-slo-burn-rate`) runs
Prometheus v3.16.0 (scraping itself and Grafana every 5 s, with the query log on) and Grafana v13.3.1 Open
Source on a Docker network, with ports published on 127.0.0.1 only. A generator, `grafana/gen_dash.py`,
writes a RED dashboard for Prometheus's own HTTP API (the service it has request and latency metrics for):
requests per second by handler, the 5xx ratio with a 1% threshold, latency p50, p90 and p99 from the
histogram, query-engine concurrency against its limit as the saturation signal, and a stat, with units,
descriptions, dashboard links and a `handler` variable. Grafana provisions the data source and four copies of
the dashboard from files through three providers. Everything is driven through the HTTP API with
standard-library Python (`grafq.py`); no browser is involved, so where the browser computes a value (the
query interval) the lab passes the value a 1,000-point panel would send, and says so. Figures are from
runs 5 and 6, which passed 6 of 6 checks each; runs 1 to 4 were of earlier versions, a review followed run 3 (the lab page lists what they taught). The host was Docker Desktop on Windows (WSL 2),
which matters for one result below.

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
alerting on symptoms, so on RED. In practice a good first service dashboard has, from the top: the SLO status
and error budget (G1); the RED panels for the service as a whole, with 4xx and 5xx shown separately and
latency for successful requests (fast failures can make latency look better); the same broken down by
endpoint or dependency through a variable; a saturation panel for the resource most likely to run out; deploy
annotations; and links to logs, traces and the runbook. Each panel has a title that states the question, a
unit and a description; thresholds carry meaning (good and bad), different units go on separate axes, and a
latency heatmap from the histogram buckets shows the whole distribution where percentiles show three points
of it. Who the dashboard is for matters too: the on-call engineer needs "is it broken and where", the owner
also needs trends.

The lab's generated dashboard follows the RED rows with units, thresholds and links; it has no SLO row
because Prometheus's API has no SLO in the lab. Its latency panel uses `histogram_quantile` over rates summed
`by (le)`, with the caveats from G4, and every `rate()` uses `$__rate_interval`:

```promql
sum by (handler) (rate(prometheus_http_requests_total{job="prometheus", handler=~"$handler"}[$__rate_interval]))
sum(rate(prometheus_http_requests_total{job="prometheus", handler=~"$handler", code=~"5.."}[$__rate_interval]))
  / sum(rate(prometheus_http_requests_total{job="prometheus", handler=~"$handler"}[$__rate_interval]))
histogram_quantile(0.99, sum by (le) (rate(prometheus_http_request_duration_seconds_bucket{job="prometheus", handler=~"$handler"}[$__rate_interval])))
prometheus_engine_queries{job="prometheus"} / prometheus_engine_queries_concurrent_max{job="prometheus"}
```

### Dashboards and data sources as code (measured)

Grafana reads provisioning files at start-up: data sources from `provisioning/datasources/`, and dashboard
*providers* from `provisioning/dashboards/`, each pointing at a directory of dashboard JSON. The lab used:

| Provider | Settings | Path |
|---|---|---|
| `poll` | `updateIntervalSeconds: 15`, `allowUiUpdates: false`, `disableDeletion: false`, `foldersFromFilesStructure: true` | bind mount from the Windows host, subfolders `team-sre/` and `team-app/` |
| `watch-bind` | `updateIntervalSeconds: 5`, folder "Watched bind mount" | bind mount from the Windows host |
| `watch-local` | `updateIntervalSeconds: 5`, folder "Watched container fs" | inside the container |

How the two modes work, from Grafana's source (`pkg/services/provisioning/dashboards/file_reader.go` and
`config_reader.go`, v13.3.1): above 10 seconds Grafana polls the directory at that interval; at 10 seconds or
less it does not poll at all but watches for file events, and re-reads the directory 5 seconds after the last
event; if the watcher cannot start, it logs "error watching folder" and polls every 30 seconds instead. A
provider without `updateIntervalSeconds` gets 10, so **watch mode is the default**.

Measured:

| Test | Result |
|---|---|
| Dashboards provisioned | all four, in folders `team-sre`, `team-app` (from the directory tree) and the two named folders |
| `meta.provisioned` of the SRE dashboard | `true`, with `provisionedExternalId` `team-sre/red-prometheus.json` |
| Saving it through `POST /api/dashboards/db` | HTTP 400, `Cannot save provisioned dashboard`; title unchanged |
| Title changed in the file on the host, polling provider (15 s) | visible after 12 to 15 s (within one interval) |
| Title changed on the host, watching provider, through the bind mount | **not seen within 60 s**; no "error watching folder" in the log, so the watcher was running but got no events |
| Then `POST /api/admin/provisioning/dashboards/reload` | the change appeared 2 s later |
| Title changed inside the container, watching provider | visible after 7 s (the 5-second quiet period plus the lab's polling) |
| File of the app-team copy deleted (`disableDeletion: false`) | dashboard gone after 5 to 7 s |

The timings are single samples per run and depend on where the poll timer happened to be; read them as
"within one interval". The helper checks every 0.5 s and starts its clock after the edit, so they slightly
understate.

That is dashboards as code working as designed: the JSON in Git is the source of truth, Grafana refuses edits
it would otherwise silently lose, and changes arrive by changing files. The watch result is specific to this
setup: Docker's documentation for Docker Desktop with WSL 2 says Linux containers receive file events only
for files stored in the Linux filesystem, and these files were on the Windows side; on a native Linux bind
mount, which shares the kernel, events normally arrive (not tested here). Either way, a provider that
"watches" can silently stop updating, so **set `updateIntervalSeconds` above 10 when files arrive through a
mount**, or call the reload API from the deployment. In Kubernetes the usual patterns are ConfigMaps collected
by a sidecar, the Grafana Operator, or Terraform's Grafana provider.

Generating the JSON matters as much as storing it. The lab's generator takes a service's parameters and
emits the same layout every time; the Grafana best-practices guide lists generation with libraries such as
grafonnet (Jsonnet) and grafanalib (Python) under its highest maturity level, and Grafana publishes a
Foundation SDK for typed dashboard code. A reviewer then reads a diff of a few lines instead of a JSON blob,
and a linter such as Grafana's `dashboard-linter` (rules for `$__rate_interval`, panel units and titles) can
run in CI.

Two newer pieces, from the Grafana 13 documentation and the lab's last section:

- **Dashboard schema v2 and the app-platform API.** Grafana 13.3.1 served
  `/apis/dashboard.grafana.app/` with versions v0alpha1, v1beta1, v1, v2alpha1, v2beta1 and v2 (preferred v2),
  and returned the same provisioned dashboard through the classic API, as a v1beta1 resource and in the v2
  schema (measured). The provisioning documentation says v2 dashboards must be provisioned in the
  Kubernetes-style resource format.
- **Git Sync** (documentation): Grafana can synchronise dashboards with a Git repository both ways, writing
  UI saves back as commits or pull requests. It answers "what about people who want to click?" without
  giving up Git as the source of truth.

### What one dashboard costs Prometheus (measured)

The lab loaded the RED dashboard the way the browser does for panels in view: the `handler` variable's
label-values request, then one `/api/ds/query` request per panel with all of that panel's queries (the
variable set to "All"). It counted the Prometheus query log and Grafana's own request counter:

| Load (last hour, 5 panels, 7 queries) | Result |
|---|---|
| Prometheus query log entries, first load | 7 (one range query per panel target) |
| `grafana_plugin_request_total{plugin_id="prometheus"}` | `queryData` +5 (one per panel request), `callResource` +1 (the variable) |
| The same load again, identical `from` and `to` | 7 more query log entries |
| Label and series API requests over both loads (not in the query log) | 2 |

Every panel query became one Prometheus range query each time, even with identical parameters, the best case
for any cache: the OSS backend forwarded every request. Grafana's server-side query caching is an Enterprise
and Cloud feature (Grafana's documentation); the Prometheus data source has a browser-side "incremental
querying" option (beta, off by default) that re-fetches only the newest part of the range, which still sends
a query per refresh. Each query was cheap here (under 3 ms on a small Prometheus), but the arithmetic
scales with people (computed): 10 viewers with the dashboard's 30-second refresh cause 10 × 7 × 120 = 8,400
range queries an hour; at a 5-second refresh, 50,400. Panels out of view and in collapsed rows do not query
until shown, repeated panels multiply the queries by the number of variable values, and variable refreshes
add label requests on top.

During an incident, when fifty people open the same dashboard with a short range and a fast refresh, that is
the load Prometheus sees on top of rule evaluation. The defences: fewer, aggregated queries; recording rules
for expensive expressions (G2, G4); sensible refresh intervals (Grafana's `min_refresh_interval` server
setting enforces a floor, 5 s by default); Prometheus's own limits (`--query.max-concurrency`,
`--query.max-samples`, `--query.timeout`); and, at scale, a caching query frontend (Thanos, Mimir; G5).
`grafana_plugin_request_total` attributes the load to Grafana.

### Why `rate()` panels go blank: `$__interval` and `$__rate_interval` (measured)

`$__interval` is the panel's step. The browser derives it from the time range divided by the number of data
points (the panel's width), rounds it to a round value, and never lets it go below a floor: the panel's
"Min interval" if set, otherwise the data source's scrape interval (`timeInterval`, 15 s if unset).
`$__rate_interval` is defined in Grafana's announcement as max(`$__interval` + scrape interval, 4 × scrape
interval), where the scrape interval is the query's "Min step" if set, otherwise the data source's setting; in
the backend code it is computed from the request's `intervalMs`. Resolved by Grafana's backend, with the data
source's scrape interval set to the real 5 s:

| Case | Range | `intervalMs` | Query Min step | Step | `$__interval` | `rate()` over it | `$__rate_interval` | `rate()` over it |
|---|---|---|---|---|---|---|---|---|
| Browser, 1,000-point panel | 5 minutes | 5,000 ms | none | 5s | `[5s]` | no points | `[20s]` | data (26 and 27 points) |
| Browser, 1,000-point panel | 1 hour | 5,000 ms | none | 5s | `[5s]` | no points | `[20s]` | data (26 and 27 points) |
| Browser, 1,000-point panel | 24 hours | 60,000 ms | none | 1m0s | `[1m]` | n/a (minutes of data) | `[1m5s]` | n/a (minutes of data) |
| Browser, 1,000-point panel | 7 days | 600,000 ms | none | 10m0s | `[10m]` | n/a (minutes of data) | `[10m5s]` | n/a (minutes of data) |
| API caller, raw interval | 5 minutes | 300 ms | none | 200ms | `[200ms]` | no points | `[20s]` | data (644 and 653 points) |
| The same, query Min step 5s | 5 minutes | 300 ms | 5s | 5s | `[5s]` | no points | `[20s]` | data (26 and 27 points) |
| Script, unrounded interval | 24 hours | 86,400 ms | none | 1m0s | `[1m]` | n/a (minutes of data) | `[1m31.4s]` | rejected by Prometheus |

With the browser's interval, a five-minute panel got a 5 s step and `rate(...[5s])`: each left-open window
held one sample of a series scraped every 5 s (G4), and `rate()` returned **no points at all**.
`$__rate_interval` resolved to 20 s, four scrapes, and returned data; on long ranges it became the interval
plus one scrape interval (1m5s, 10m5s), so no samples fall between windows. An API caller passing a raw 300
ms (or a panel whose Min interval is set below the scrape interval, which replaces the data source floor) got
`[200ms]`. Use `$__rate_interval` in every `rate()` and `increase()` on a dashboard, and keep the data
source's scrape interval equal to the real one: Grafana's documentation names the opposite mistake as a common
pitfall, the setting left at the 15 s default while Prometheus scrapes every 60 s, which makes even
`$__rate_interval` too short.

One more behaviour, relevant to scripts and tools that call the query API directly (measured): with an
unrounded `intervalMs` of 86,400 ms, Grafana built `[1m31.4s]` (Go's duration format), which Prometheus
rejected with a parse error, because PromQL does not accept a decimal number in front of a unit (`91.4` or
`1m31s400ms` would parse). The browser rounds the interval first, so dashboards do not hit this; a script that
passes raw values can.

### Sprawl: what it looks like and how to stop it (measured, documentation and practice)

Sprawl is the uncontrolled growth of dashboards: copies made to change "one thing", one-off investigations
that are never deleted, and no owner. In the lab, three copies posted through the API (as export and import,
or a script, would make them) brought the instance to six dashboards, all carrying the original's tags, since
the JSON carries them; Grafana 13's "Save as" form, by its source code, does not copy tags by default for a
copy of an existing dashboard. Each copy kept its own history (three saves made version 3). The
`grafana_stat_totals_dashboard` metric Grafana exposes read 4 while the search API listed 3, and was still 4
a minute later with 6: by Grafana's source, these totals are first computed 30 to 120 seconds after start and
then every `total_stats_collector_interval_seconds`, 1,800 by default. They suit trends; the search API gives
the current list.

The Grafana best-practices guide describes a maturity model; its controls, and the practice around them:

- **Variables instead of copies** (guide): one dashboard with `$service`, `$cluster` or even `$datasource`
  variables, and links with URL parameters, instead of a copy per service or environment. When copying is
  unavoidable, rename and do not copy the tags (guide).
- **Version control and generation** (guide): dashboard JSON in version control, generated with scripting
  libraries, no editing in the browser.
- **Read-only provisioning** (provisioning documentation): `allowUiUpdates: false` makes the file the only way
  to change a provisioned dashboard, as measured.
- **A place to experiment** (guide): a separate Grafana instance for experiments, or a `TEST:` prefix and
  deletion afterwards.
- **Ownership** (practice): a folder per team with folder permissions, library panels for shared pieces, and
  an owner for every dashboard.
- **Directed browsing** (guide): alerts link to dashboards, dashboards link to each other, a dashboard of
  dashboards lists the approved ones.
- **Regular review** (guide): remove dashboards that are no longer relevant; Grafana Enterprise has usage
  insights for finding unused ones, otherwise usage has to come from access logs.

## Hands-on

```bash
bash labs/14-slo-burn-rate/run-g6.sh          # about 6 minutes; needs Docker and Python
KEEP=1 bash labs/14-slo-burn-rate/run-g6.sh   # keep Grafana on http://127.0.0.1:13001 (user admin, password in the work folder's grafana-admin.txt) and Prometheus on :9098
```

What the lab used:

```text
python grafana/gen_dash.py out.json red-sre "RED: Prometheus API (SRE)" red generated sre
provisioning/datasources/prom.yml, provisioning/dashboards/providers.yml
GET  /api/search?type=dash-db, /api/dashboards/uid/<uid>, /api/folders, /api/dashboards/uid/<uid>/versions, /metrics
GET  /apis/dashboard.grafana.app/, .../v1beta1/namespaces/default/dashboards/<uid>, .../v2/...
POST /api/dashboards/db, /api/ds/query, /api/admin/provisioning/dashboards/reload
GET  /api/datasources/uid/prom/resources/api/v1/label/handler/values (the variable)
Prometheus: global.query_log_file, then counted lines
```

Break-it exercises (predict first):

1. Set `allowUiUpdates: true` on the `poll` provider, save a change through the API, then edit the file. Which
   version wins?
2. Change the generator to use `[5m]` instead of `$__rate_interval`, and query a 30-minute range at 1,000
   points. What does the panel show at the start of the range?
3. Make the Requests panel repeat for each value of `$handler`. How many queries does one load send now?
4. Set the data source's `timeInterval` to 60s while Prometheus still scrapes every 5 s. What does
   `$__rate_interval` become, and what is lost?
5. Remove `updateIntervalSeconds` from the `poll` provider and edit a file on the host. What happens, and why?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| `rate()` panel empty when zoomed in, fine zoomed out | `[$__interval]` or a fixed range shorter than two scrapes | Query inspector shows `[5s]` at a 5 s scrape | `$__rate_interval` |
| `rate()` empty even with `$__rate_interval` | Data source scrape interval set lower than the real one | `timeInterval` versus the scrape config | Make them equal |
| File changes to dashboards never show up | Watch mode (unset or 10 s or less) on a mount that drops events | Edit on disk, no change, no "error watching folder" | `updateIntervalSeconds` above 10, or the reload API |
| "Cannot save provisioned dashboard" | `allowUiUpdates: false` on a provisioned dashboard | The dashboard's provisioning metadata | Change the source in Git; export and open a pull request; or Git Sync |
| UI edits lost after a restart or deploy | `allowUiUpdates: true`, then the file overwrote the database copy | Version history | Make Git the only source; read-only provisioning |
| Prometheus slow during incidents | Many viewers, short refresh, many panel queries, repeats, no server cache | Query log, query-range request rate, `grafana_plugin_request_total` | Fewer and recorded queries, refresh floor, query limits, caching frontend |
| Tag searches return the wrong dashboards | Copies kept the original tags | Search by tag | Rename copies, drop tags; delete copies |
| Dozens of near-identical dashboards | Copies per service or environment | Search titles | Variables, links with URL parameters, generation |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Hand-built dashboards in the UI | Fast to start | Drift, sprawl, no review |
| Exported JSON in Git, provisioned | Versioned, reviewable, reproducible | JSON diffs are hard to read |
| Generated (Jsonnet, Python, Foundation SDK) | Consistency, small diffs, reuse | A build step and a library to learn |
| Terraform Grafana provider or the operator | Same lifecycle as other infrastructure | Another state to manage |
| Git Sync | UI editing with Git as the record | Newer; review flow to set up |
| Read-only provisioning | No silent drift | Experiments need another instance |
| Fast refresh (5 s) | Feels live | Query load multiplies by viewers |
| One dashboard with variables | Less sprawl | Variables can hide that a view is unusual |

## Production concerns

- **Treat dashboards as code:** generated, linted, reviewed, provisioned read-only (or Git Sync), with owners.
- **Data source settings:** the real scrape interval as `timeInterval`, POST for long queries, timeouts.
- **Protect the backend:** a minimum refresh interval, recording rules behind heavy panels, Prometheus query
  limits, and a caching frontend at scale.
- **Link everything:** alerts to dashboards, dashboards to runbooks, logs and traces (G7, G8), deploy
  annotations, and the SLO dashboard at the top.
- **Review regularly:** delete dashboards nobody opens, merge copies into variables.

## Common misconceptions

- **"More panels make a better dashboard."** Every panel in view is a request per viewer per refresh; in the
  lab one dashboard was seven Prometheus queries per load, forwarded every time.
- **"`$__interval` is the right range for `rate()`."** It resolved to 5 s on a five-minute panel at a 5 s scrape
  interval, and the panel was empty.
- **"Watching for file changes is instant."** Even when it works it waits 5 s after the last event; through the
  bind mount on this Docker Desktop host it never saw a change.
- **"Provisioned dashboards can still be fixed in the UI."** Saving was refused (HTTP 400) with
  `allowUiUpdates: false`.
- **"Grafana's dashboard count metric is live."** It is recomputed every 30 minutes by default; it stayed at 4
  while the real count went from 3 to 6.

## Interview section

### Say it out loud (about 60 seconds)

> A service's first dashboard answers "is it healthy for users?": the SLO and error budget at the top, then
> RED, request rate, error ratio and latency percentiles from histograms, then the same split by endpoint or
> dependency through variables, a saturation panel for whatever runs out first, deploy annotations and links
> to logs, traces and the runbook. USE, utilisation, saturation and errors per resource, is for finding the
> bottleneck afterwards. I keep dashboards as code: generated from a template, linted and reviewed in Git, and
> provisioned read-only; in a lab Grafana refused to save a provisioned dashboard, and a polling provider picked
> up file changes within its interval, while a file watch through a Docker Desktop bind mount never fired, so I
> set the interval above ten seconds or call the reload API. Every panel query hits Prometheus for every viewer
> on every refresh, and the open-source backend forwarded identical requests every time, so I keep dashboards
> lean, use recording rules and set a refresh floor. Every rate uses `$__rate_interval`, because `$__interval`
> resolved to the 5-second scrape interval on a short range and the panel went blank. Sprawl I fight with
> variables instead of copies, team folders, review and deletion.

### Fundamental

**Q1. What goes on a service's first dashboard?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Dashboards that answer questions, not metric dumps.

**Strong answer.** It should answer one question first, for the on-call engineer: are users being served
well? So at the top the SLO and remaining error budget; then RED: requests per second, the error ratio with
4xx and 5xx apart, and latency as p50/p90/p99 from a histogram (summed `by (le)` before the quantile, G4), for
successful requests, with a heatmap if the distribution matters; then the same broken down by endpoint or
dependency through variables; then saturation for the resource most likely to run out (connection pool, CPU
throttling, queue depth); deploy annotations; and links to logs, traces, the runbook and the dependencies'
dashboards. Each panel has a clear title, a unit, a description and meaningful thresholds. USE dashboards per
resource sit one level down, for finding the cause.

**Follow-ups.** *Why not CPU first?* Users do not feel CPU; it is a cause, found after RED shows a symptom.
*Averages?* Not for latency; percentiles, a heatmap or the share under a threshold.

</details>

**Q2. Why do `rate()` panels sometimes go blank when you zoom in?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Grafana's interval variables and PromQL ranges.

**Strong answer.** The panel's step, `$__interval`, shrinks with the time range down to the data source's
scrape interval. If the query uses `rate(x[$__interval])`, the window can hold a single sample: in a lab with
a 5 s scrape interval, a five-minute panel resolved it to `[5s]`, which holds one sample because ranges are
left-open, and `rate()` returned nothing. `$__rate_interval`, max(interval + scrape interval, 4 × scrape
interval), resolved to 20 s there and returned data, and to the step plus one scrape interval on long ranges.
So: `$__rate_interval` everywhere, and the data source's scrape interval set to the real one; if it says 15 s
while Prometheus scrapes every 60 s, even `$__rate_interval` is too short.

**Follow-ups.** *Fixed `[5m]`?* Fine for alerts; on dashboards it smooths short ranges and can skip samples
between steps on long ones. *A panel Min interval below the scrape interval?* It replaces the floor; a raw
300 ms interval gave `[200ms]`.

</details>

### Senior

**Q3. How do you manage dashboards for 50 teams so they stay correct?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Dashboards as code and operational discipline.

**Strong answer.** Dashboards are code: generated from a shared library (Jsonnet, Python or the Foundation
SDK) so every service gets the same RED layout from a few parameters, linted in CI (for example
`dashboard-linter` rules for `$__rate_interval` and units), reviewed like any other change, and provisioned
into Grafana read-only with a folder per team, folder permissions and library panels for shared pieces. In a
lab, a provisioned dashboard could not be saved through the API (HTTP 400), so nobody's UI edit is silently
overwritten, and a polling provider picked up file changes within its interval; a watch-based provider, the
default when no interval is set, never saw a change through a Docker Desktop bind mount, so I set the interval
above ten seconds or have the deployment call the reload API. Data sources are provisioned too. For people
who want to click, a sandbox instance or Git Sync, which writes UI saves back to Git as commits or pull
requests. With Terraform or the operator, drift is detected on every apply.

**Follow-ups.** *Kubernetes?* ConfigMaps collected by a sidecar, the operator, or the Terraform provider.
*The new v2 schema?* Provisioned as Kubernetes-style resources; the API serves both.

</details>

**Q4. Prometheus gets slow every time there is an incident. What could the dashboards have to do with it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Query load from dashboards.

**Strong answer.** Every panel in view sends a request per viewer per refresh, one Prometheus query per
target, plus label requests for variables. In a lab one RED dashboard sent seven range queries per load from
five panel requests, and loading it again with identical parameters sent all seven again: the open-source
backend forwarded every request (server-side query caching is an Enterprise and Cloud feature). Ten people
with a 30-second refresh is 8,400 queries an hour from one dashboard (computed); in an incident fifty people
open it with short ranges and fast refresh, and repeated panels multiply it further. I would confirm it in
the query log or the query-range request rate, attribute it with `grafana_plugin_request_total`, then cut the
cost: recording rules for heavy expressions, fewer and more aggregated panels, a minimum refresh interval,
Prometheus query limits, and at scale a caching query frontend.

**Follow-ups.** *Which panels are worst?* Unaggregated selectors over high-cardinality metrics, long ranges
with small steps, regexes over all values of a variable, the "Both" query type that runs instant and range
queries. *Alerting?* Rules run in Prometheus, or as Grafana-managed rules that also query it, and should not
depend on anyone looking.

</details>

### Staff

**Q5. Your company has 4,000 dashboards and nobody can find anything. What do you do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Sprawl, ownership and change management.

**Strong answer.** Measure first: list dashboards with the search API (Grafana's dashboard count metric is
recomputed every 30 minutes by default, so not a live count), group by folder and owner, and find usage from
Enterprise usage insights or access logs. Then set the target state: a small set of generated, owned
dashboards per service (SLO and RED on top, drill-downs below), a dashboard of dashboards linked from alerts,
and variables instead of per-environment copies, since copies miss fixes and, when made by export or API,
carry the original's tags into every search. Move teams over by generating their standard dashboards for
them, freeze ad-hoc creation in production (read-only provisioning or Git Sync, a sandbox for experiments),
announce a deletion date for unowned and unused dashboards, and keep a quarterly review. Track the count and
the time-to-find as outcomes.

**Follow-ups.** *Resistance?* Generated dashboards that are better than the copies they replace. *What do you
never delete?* Anything linked from an alert or runbook, until the link moves.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Methods | RED per service (rate, errors, duration); USE per resource (utilisation, saturation, errors); golden signals add saturation to RED |
| First dashboard | SLO and budget, RED (4xx and 5xx apart), breakdown by variable, saturation, annotations, links |
| Provisioning (measured) | saving a provisioned dashboard: HTTP 400 "Cannot save provisioned dashboard"; folders from the file tree |
| File changes (measured) | polling: within one interval; watching (the default at 10 s or unset) re-reads 5 s after events; a Docker Desktop bind mount gave no events; reload API worked |
| Load (measured) | 5 panel requests, 7 Prometheus queries, plus 1 variable request per load; forwarded again on an identical reload |
| Load (computed) | viewers × queries × refreshes per hour: 10 × 7 × 120 = 8,400 at a 30 s refresh |
| Intervals (measured) | 5-minute panel at a 5 s scrape: `$__interval` 5 s, `rate()` empty; `$__rate_interval` 20 s |
| `$__rate_interval` | max(interval + scrape interval, 4 × scrape interval) |
| Sprawl | variables not copies; owners and folders; generated, reviewed, read-only; review and delete |

## Self-check

<details markdown="1"><summary>1. Why did the bind-mount watch provider never see the file change, and what fixed it?</summary>

At `updateIntervalSeconds` of 10 or less Grafana only watches for file events, and on Docker Desktop with WSL
2 the edits to files on the Windows side produced no events in the container; the watcher had not failed, so
there was no fallback to polling. The reload API, or a polling interval above 10 s, picks the change up.

</details>

<details markdown="1"><summary>2. Why did the five-minute rate() panel with $__interval return no points?</summary>

The browser's interval never goes below the data source's 5 s scrape interval, so the step and the window were
5 s; a left-open 5 s window holds one sample of a series scraped every 5 s, and `rate` needs two.

</details>

<details markdown="1"><summary>3. How many Prometheus queries do 20 viewers cause in an hour on a 7-query dashboard with a 1-minute refresh?</summary>

20 × 7 × 60 = 8,400 range queries, plus variable requests, since the open-source backend forwards every panel
query.

</details>

<details markdown="1"><summary>4. What does $__rate_interval resolve to with a 5 s scrape interval on a 24-hour panel with a 1-minute interval?</summary>

max(1m + 5s, 4 × 5s) = 1m5s, as measured.

</details>

<details markdown="1"><summary>5. Why are copied dashboards worse than a dashboard with a variable?</summary>

They miss later fixes to the original, multiply the number of dashboards to search, and, when copied as JSON,
keep the original's tags, so tag searches return them as false matches.

</details>

## Sources

- Grafana documentation: provisioning (data sources, dashboard providers, `updateIntervalSeconds` and file
  watching, `allowUiUpdates`, `disableDeletion`, `foldersFromFilesStructure`, v2 resources); dashboard best
  practices (RED, USE, golden signals, maturity model, sprawl); Prometheus data source template variables,
  query editor and configuration (incremental querying); query caching (Enterprise and Cloud); Git Sync.
  <https://grafana.com/docs/grafana/latest/administration/provisioning/>,
  <https://grafana.com/docs/grafana/latest/visualizations/dashboards/build-dashboards/best-practices/>,
  <https://grafana.com/docs/grafana/latest/datasources/prometheus/template-variables/>,
  <https://grafana.com/docs/grafana/latest/administration/data-source-management/>,
  <https://grafana.com/docs/grafana/latest/as-code/observability-as-code/>
- Grafana source v13.3.1: `pkg/services/provisioning/dashboards/file_reader.go` and `config_reader.go`
  (watch and poll), `pkg/infra/usagestats/statscollector/service.go` and `conf/defaults.ini` (stats interval).
  <https://github.com/grafana/grafana/tree/v13.3.1>
- Grafana blog, "New in Grafana 7.2: $__rate_interval for Prometheus rate queries that just work" (2020).
  <https://grafana.com/blog/2020/09/28/new-in-grafana-7.2-__rate_interval-for-prometheus-rate-queries-that-just-work/>
- Tom Wilkie, "The RED method: how to instrument your services" (Grafana blog, 2018).
  <https://grafana.com/blog/2018/08/02/the-red-method-how-to-instrument-your-services/>
- Brendan Gregg, "The USE Method". <https://www.brendangregg.com/usemethod.html>
- Google, *Site Reliability Engineering* (2016), chapter "Monitoring Distributed Systems" (the four golden
  signals). <https://sre.google/sre-book/monitoring-distributed-systems/>
- Docker documentation, best practices for Docker Desktop with WSL 2 (file events and the Linux filesystem).
  <https://docs.docker.com/desktop/features/wsl/best-practices/>
- Grafana Foundation SDK <https://github.com/grafana/grafana-foundation-sdk>; dashboard linter
  <https://github.com/grafana/dashboard-linter>
