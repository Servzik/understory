# Part G cheat sheet: Observability and SRE

One screen per chapter, written with the chapters. Figures marked measured come from the labs.

## G1 SLIs, SLOs, SLAs and error budgets

**The 60-second version.** SLI = good events / valid events, measured where users feel it. SLO = target
over a rolling window (the workbook suggests four weeks). Budget = 1 - SLO: 99.9% is 43.2 minutes or 0.1% of
requests per 30 days. Request-based budgets follow user impact. Latency SLIs need a histogram bucket at the
threshold; queues need freshness SLIs. An error-budget policy decides what happens when the budget runs
out. Never 100%.

| | |
|---|---|
| Budgets, 30 days | 99% 432 min; 99.5% 216; 99.9% 43.2; 99.95% 21.6; 99.99% 4.32; 99.999% 26 s |
| Highest burn | 1/(1 - SLO); 14.4x reachable only above 93.06% |
| Request versus time (computed) | 10-minute outage: 6.9% (quiet) or 69.4% (peak) of a request budget; 23.1% of a time budget |
| Latency buckets (measured) | true share under 300 ms 0.805: `le="0.25"` 0.754, `le="0.5"` 1.000, `histogram_fraction` 0.803; p99 0.490 s against a true 0.442 s |
| Valid events | exclude verified client errors; your own 429s and auth failures count |
| Dependencies | five at 99.95% in series: at most about 99.75% |

```promql
sum(rate(http_requests_total{code!~"5.."}[30d])) / sum(rate(http_requests_total[30d]))     # availability SLI
sum(rate(req_seconds_bucket{le="0.3"}[30d])) / sum(rate(req_seconds_count[30d]))            # latency SLI at 300 ms
1 - (sum(increase(http_requests_total{code=~"5.."}[30d])) / sum(increase(http_requests_total[30d]))) / 0.001   # budget remaining
```

## G2 Burn-rate alerting

**The 60-second version.** Burn rate = error ratio / budget. Page when an hour spends 2% (14.4x) or six hours
5% (6x), each with a short window a twelfth as long; ticket for 10% in three days (1x), often also in a day
(3x). The long window gives evidence, the short one makes the alert stop, and can make it flap. Detection is
about window x (threshold - background) / (burn - background). Missing data makes every ratio empty: add
`absent_over_time`. Test rules with promtool.

| | |
|---|---|
| Noise (measured) | naive 5 m threshold: 388 to 422 episodes in six normal days at 10 rps; burn-rate expressions: 0 |
| Detection (measured) | 20x: 40 to 43 min, 1.93 to 2.02% spent; 7x: 294 to 321 min, 4.89 to 4.95%; 2x: ticket after about 1,445 min |
| Reset and flapping (measured) | after a 10-minute outage: 1 h alone 59 min, with 5 m 4 min; 6 h/30 m pair 4 to 13 episodes in a 7x incident |
| Edges (measured) | blip pages; gap empties ratios; one error in a quiet hour 123x; unmatched guard returns no series |
| promtool (measured) | fired at minute 61; with `for: 2m` at 63; agrees with range queries minute for minute |

```promql
( slo:error_ratio:rate1h > 14.4 * 0.001 and slo:error_ratio:rate5m > 14.4 * 0.001 )
or ( slo:error_ratio:rate6h > 6 * 0.001 and slo:error_ratio:rate30m > 6 * 0.001 )
absent_over_time(http_requests_total{job="api"}[5m])
```

## G3 Prometheus internals

**The 60-second version.** Series = metric name + exact label set. Scrapes append to the in-memory head
(WAL for durability, full chunks mmapped); every 2 h the head becomes an immutable block and is truncated.
Memory follows head series, including churned ones until truncation. Vanished series get staleness markers;
explicitly timestamped ones do not, and Pushgateway values never vanish because the gateway keeps exposing
them. `sample_limit` (counted after metric relabelling) fails a whole scrape. Restarts replay the WAL.

| | |
|---|---|
| Series math | histogram with 4 buckets = 7 series per label combination; Prometheus adds 5 series per target |
| Memory (measured) | about 1,010 bytes of heap and 1,500 to 2,100 of resident memory per head series with a few samples |
| Churn (measured) | 20,000 live, 4 label changes: head +80,000 until compaction |
| Staleness (measured) | gone within one scrape; explicit timestamp lingers 5 min |
| Limits (measured) | `sample_limit` exceeded: `up` 0, nothing queryable, yet 993 series created per new label set; counted after metric relabelling |
| Restart (measured) | SIGKILL kept every sample up to the kill; replay about 0.5 s at about 325,000 series |
| Layout | `wal/` 128 MB segments, `chunks_head/`, blocks with `chunks/ index meta.json tombstones` |
| GOMEMLIMIT (measured) | 90% of the container limit by default in 3.x |

```promql
prometheus_tsdb_head_series
rate(prometheus_tsdb_head_series_created_total[5m])
topk(10, count by (__name__) ({__name__=~".+"}))      # expensive; prefer /api/v1/status/tsdb
```

## G4 PromQL mastery

**The 60-second version.** Ranges are left-open. `rate` is reset-aware and extrapolated; `increase` is not
necessarily an integer; `irate` depends on the step. Rate before sum. Binary operators need identical
labels: `on`, `ignoring`, `group_left`. 0/0 is NaN and every comparison with NaN except `!=` is false. Histogram
quantiles interpolate, and a quantile in `+Inf` reads as the top finite boundary; aggregate buckets `by (le)`,
never average quantiles; native histograms are far more precise.

| | |
|---|---|
| `increase` (measured) | +1-per-minute counter at 15 s scrapes: 1.333 or 0; `anchored`: 1 |
| Short range (measured) | `rate(x[1m])` at 60 s scrapes: empty |
| Order (measured) | after one restart: `sum(rate())` 1.30, `rate(sum())` 9.68 (true 1.33) |
| `irate` (measured) | spike 20.07/s at a 15 s step, invisible (0.067) at 60 s |
| Matching (measured) | extra label: empty; many-to-one: needs `group_left`; duplicate info series: error, fixed by `topk by (instance) (1, ...)` |
| Quantiles (measured) | true p90 0.050 read 0.099; average of p90s 0.52; no `le`: empty plus warning; native within 1.4%, four classic buckets up to 14.5% off |

```promql
sum by (job) (rate(http_requests_total[5m]))
rate(http_errors_total[5m]) / ignoring(code) group_left rate(http_requests_total[5m])
rate(x[5m]) * on (instance) group_left (version) build_info
histogram_quantile(0.9, sum by (le) (rate(req_seconds_bucket[5m])))
histogram_quantile(0.9, sum(rate(req_seconds[5m])))      # native histogram: no le
increase(x[5m] anchored)                                 # exact difference, no extrapolation
```

## G6 Grafana and dashboard design

**The 60-second version.** A dashboard answers a question: SLO and budget, then RED per service, then
breakdowns by variable, saturation, and links. USE is for resources. Dashboards are code: generated, in Git,
provisioned read-only, polled (`updateIntervalSeconds` above 10; unset means watch mode) rather than watched
on mounts. Every panel in view is a request per viewer per refresh, forwarded by the OSS backend every time.
Use `$__rate_interval` in every `rate()`. Fight sprawl with variables, owners, review and deletion.

| | |
|---|---|
| Methods | RED (rate, errors, duration) per service; USE (utilisation, saturation, errors) per resource; golden signals = RED + saturation |
| Provisioning (measured) | provisioned dashboard save: HTTP 400; folders from the file tree; deletion follows the file |
| File changes (measured) | polling: within one interval; watch through a Docker Desktop (WSL 2) bind mount: never, reload API fixed it; watch inside the container: about 7 s (a 5 s quiet period after the last event) |
| Load (measured) | 5 panel requests, 7 Prometheus queries plus 1 variable request per load, again on an identical reload |
| Intervals (measured) | 5-minute panel at a 5 s scrape: `$__interval` 5 s, empty `rate()`; `$__rate_interval` 20 s |
| Formula | `$__rate_interval` = max(`$__interval` + scrape interval, 4 × scrape interval) |

```yaml
# provisioning/dashboards/providers.yml
apiVersion: 1
providers:
  - name: dashboards
    type: file
    updateIntervalSeconds: 30        # > 10: poll (safe on mounts)
    allowUiUpdates: false            # Git is the source of truth
    options: {path: /var/lib/grafana/dashboards, foldersFromFilesStructure: true}
```

## G7 OpenTelemetry and tracing

**The 60-second version.** Spans sharing a trace ID form a trace; context crosses services in `traceparent`
(`00-trace-parent-flags`), injected by the caller and extracted by the callee, and one hop that does not
propagate splits the trace. SDKs export OTLP to Collectors: receivers, processors (memory_limiter, batch,
tail_sampling), exporters, connectors (span_metrics). Head sampling is cheap and blind; tail sampling keeps
errors and slow traces but needs every span of a trace at one Collector, so route by trace ID. Metrics come
from all spans.

| | |
|---|---|
| `traceparent` (measured) | flags `03` = sampled + random trace ID |
| Broken propagation (measured) | one non-propagating hop: two traces per request |
| Head 10% | about 100 of 1,000 traces, complete; error traces kept: 2 expected, 0 to 4 normal (computed) |
| Tail (measured) | 20 of 20 errors, 10 of 10 slow, about 10% of the rest |
| Split gateways (measured) | 1 or 2 of 20 error traces complete (the trace-ID-hashed 10% share stayed consistent); with `load_balancing` by trace ID 20 of 20 |
| Defaults | `decision_wait` 30 s, `num_traces` 50,000 (traces), `decision_cache` off, span_metrics flush 60 s; old component names are deprecated aliases |

```yaml
exporters:
  load_balancing:                  # agent tier in front of tail-sampling gateways
    routing_key: traceID
    protocol: {otlp: {tls: {insecure: true}}}
    resolver: {dns: {hostname: otel-gateway-headless.observability.svc.cluster.local, port: 4317}}
```

## G8 Logging: Loki and ELK

**The 60-second version.** Elasticsearch indexes fields and answers any search from the index; Loki indexes only
labels and scans compressed chunks. Labels are low-cardinality; IDs go in the line or structured metadata. Both
guard against unbounded keys: Loki refuses new streams beyond a per-tenant limit, a plain Elasticsearch index
refuses documents beyond 1,000 fields, and a logs data stream ignores the extra fields. A pipeline needs saved
file offsets, a queue on disk and retries sized for the outage; even then a crash can cost the last few lines.

| | |
|---|---|
| Storage (measured, 53 MiB raw) | Loki about 10 MiB of chunks; plain index 47 to 52 MiB; logs data stream 28 to 31 MiB (across runs) |
| Queries (measured) | Loki: about 40,000 lines read for one service, all 200,000 for a needle; Elasticsearch: milliseconds |
| Loki limits (measured) | 5,000 streams per tenant; then new streams refused for everyone; existing streams continue; 429 pushes partly stored |
| Elasticsearch limits (measured) | plain index refuses beyond 1,000 fields; logs data stream ignores the rest |
| Pipeline (measured) | outage 600/600; kill with in-memory queue: one large gap; disk queue + offsets: a handful lost; plus synchronous emitter: none |
| Retries | `max_elapsed_time` 300 s by default, then dropped |

```yaml
extensions: {file_storage: {directory: /var/lib/otelcol/state}}
receivers:
  file_log: {include: [/var/log/app/*.log], storage: file_storage}
exporters:
  otlp_http/loki:
    endpoint: http://loki:3100/otlp
    sending_queue: {enabled: true, storage: file_storage}
    retry_on_failure: {enabled: true, max_elapsed_time: 0s}   # 0: retry until the queue fills
# and, where the last lines matter: --feature-gates=stanza.synchronousLogEmitter (alpha)
```

## G10 Alert design and on-call health

**The 60-second version.** Page on user-visible symptoms that need judgement now; causes go to tickets and
dashboards. Alertmanager routes (first match wins), groups (one notification per group), waits (group_wait,
group_interval, repeat_interval), inhibits (a page mutes its tickets) and silences. Flapping: `for` against blips,
`keep_firing_for` against gaps; Alertmanager samples groups at ticks, so flaps and pages differ. A dead Prometheus leaves its alerts firing for up to 4 min, so the dead man's
switch is external and alerts on silence. Measure pager load per alert and cut the ones nobody acts on.

| | |
|---|---|
| Timers (defaults) | group_wait 30s, group_interval 5m, repeat_interval 4h |
| Grouping (measured) | 50 alerts: 1 notification by `[alertname, service]`, 50 by instance |
| Inhibition (measured) | service page muted all 50 instance tickets (`equal: [service]`) |
| Flapping (measured) | 5 firings in Prometheus became a few notifications (Alertmanager samples at ticks); `for: 10s`: none; `keep_firing_for: 30s`: one alert |
| Dead Prometheus (measured) | Watchdog kept firing for minutes (end time = last send + 4 x max(eval interval, resend delay 1m)) |
| On-call (SRE book) | at most 2 incidents per 12-hour shift (a ceiling; median 0); at most 25% on call; 8 people for one site |
| Test | `promtool test rules`, `amtool check-config`, `amtool config routes test` |

```yaml
route:
  receiver: ticket
  group_by: [alertname, service]
  routes:
    - {matchers: ['alertname="Watchdog"'], receiver: deadman, repeat_interval: 1m}
    - {matchers: ['severity="page"'], receiver: page}
inhibit_rules:
  - {source_matchers: ['severity="page"'], target_matchers: ['severity="ticket"'], equal: [service]}
```

## G11 Incident command and postmortems

**The 60-second version.** Declare early; one incident commander who decides and does not debug; operations change
the system, communications send updates on a clock, a scribe keeps the timeline. Stop the bleeding before the root
cause, and verify every mitigation against the SLI: in the drill a rollback of an unrelated deploy changed nothing
until a feature flag did, and the wrong step cost its verification window. Count impact from request records. Postmortems are blameless, and their action items are
concrete, typed, owned, ticketed and tracked to done.

| | |
|---|---|
| Declare | customer-visible, second team needed, or unsolved after an hour (SRE book) |
| IC | holds state, assigns named time-boxed tasks, decides, explicit handoff; never fixes |
| Priorities | stop the bleeding, restore service, preserve evidence |
| Detection (measured) | fault to page about 23 to 33 s in the drill: the long window crosses after about W x T / e, then group_wait |
| Verify | a wrong step costs the verification window x the error rate; reading first pays only if quicker; act and read in parallel |
| Impact (measured) | client failures = Prometheus counter difference; `increase()` extrapolates; export counters from 0 |
| Postmortem | triggers set in advance; blameless; counted impact; timeline; contributing factors and trigger |
| Action items | concrete; prevent / mitigate / detect; priority; owner; ticket; due date; reviewed to done |

## G12 Capacity planning and load testing

**The 60-second version.** Test user traffic with an open model (arrivals on a schedule); a closed-loop test hides
stalls (coordinated omission) and an under-provisioned open-loop test drops iterations and turns closed. Latency is
service time plus waiting, and waiting grows like rho / (1 - rho): usable capacity is the highest load that meets
the latency objective. Little's law checks tests and sizes pools. CPU limits throttle bursts at low average use;
size thread pools to the limit. Plan for peak, failures (N+1, N+2) and lead time against a forecast.

| | |
|---|---|
| Stall test (measured) | closed: p99 about 7 ms, 10 requests sent in 2 s; open: p99 about 1.7 s, 200 sent |
| Capacity (measured) | a 4 x 10 ms pool did about 375 to 390 a second, not 400: measure at saturation |
| Knee (measured) | p99 within 35% of a D/M/4 simulation to 90%; past capacity the queue grows without limit |
| Little's law | in flight = rate x time; client and server matched within about 6% in the lab |
| CPU limit (measured) | bursts at half a 2-CPU limit: GOMAXPROCS 32 throttled nearly always and cost 2x CPU per request; default 2 rarely |
| Percentiles | never average them; merge histograms; fan-out to 100 backends hits a p99 63% of the time |
| k6 | constant-vus (closed), constant-arrival-rate (open); dropped_iterations; batchPerHost 6 by default |

```javascript
export const options = { scenarios: { s: { executor: 'constant-arrival-rate', rate: 100, timeUnit: '1s',
  duration: '30s', preAllocatedVUs: 400, maxVUs: 1000 } } };   // and check dropped_iterations afterwards
```

## G14 Reliability patterns

**The 60-second version.** Timeouts above the dependency's normal tail and inside the deadline; deadlines propagated.
Retries only for transient, idempotent failures, at one layer, with backoff and jitter and within a budget.
Circuit breakers fail fast; servers shed load with bounded queues and cancellation. A metastable failure is a
vulnerable system pushed by a trigger into overload that retries and wasted work keep alive: reduce load to escape.

| | |
|---|---|
| Timeout (measured) | 15 ms against a 10 ms mean, one retry, half load: the service collapsed for whole stretches; 50 ms: 1% retried |
| Retry storm (measured) | 3 s stall at 70% load, 3 immediate retries: 4 attempts per request, goodput 0 twenty to forty seconds later |
| Hidden capacity | about capacity / (1 + retries): 25% with 3 retries |
| Backoff + jitter (measured) | the same: spreads retries, does not reduce them |
| Fixes (measured) | 10% retry budget, circuit breaker, a bounded queue at the service: all recovered |
| Overload (measured) | 150%: unbounded queue goodput 0; bounded queue about capacity |
| Layers | Amazon's example: 5 layers x 3 tries = 243 times the load at the bottom |

## G15 Disaster recovery: RPO, RTO, multi-region

**The 60-second version.** RPO and RTO per data set, from business impact; the strategy follows (backup and restore,
pilot light, warm standby, active/active). Async replication's RPO is the lag at failure; sync costs a round trip per
commit and stops writes with one standby. Fence before promoting; fail-back with pg_rewind discards the old primary's
divergent writes. Backups and a WAL archive for bad writes; the archive's RPO is bounded by archive_timeout. Drills
measure the real numbers.

| | |
|---|---|
| Async RPO (measured) | usual lag 0.27 to 2.08 ms; a 10 s disconnect, then failover: 2252 to 2288 acknowledged writes lost |
| Sync (measured) | p50 5.30 to 5.36 ms against 2.57 to 2.61 ms; standby cut then primary killed: 0 of 983 to 1081 lost; a 6.4 to 6.6 s cut: no commits for 6.2 to 6.8 s |
| Across regions | at least one round trip per commit: a 70 ms round trip is about 14 commits a second per session (computed) |
| Split brain (measured) | an unfenced old primary took 250 writes; fail-back discarded them |
| pg_rewind | needs checksums or `wal_log_hints`; copies the source's config: fix `primary_slot_name` and `primary_conninfo` |
| PITR (measured) | `recovery_target_time`, `recovery_target_inclusive = false`, `recovery_target_action = 'promote'`: 2829 to 4629 ms for 307 MB |
| Archive RPO (measured) | `archive_timeout` 10 s: the last 1.5 to 9.0 s lost |
| Proof | drills: missing acknowledged writes (RPO), alert to verified service (RTO) |

## G16 Database reliability

**The 60-second version.** A connection is a process: pool them, queue in a pooler, size the pool by test from about
twice the cores; transaction pooling breaks session state, and one PgBouncer process is one core. Patroni fences with
a leased leader lock in etcd: never two primaries, but an isolated primary acknowledges writes until it demotes, which
async replication loses and `synchronous_mode` does not. Unplanned failover waits for the lease; planned takes a second.

| | |
|---|---|
| Connection cost (measured) | 95078 to 96710 -> 1541 to 1554 a second with a new connection per transaction; 1.20 to 1.21 MiB idle |
| Connection limit (measured) | ordinary roles refused near `max_connections`; PgBouncer: 400 clients on 20 connections |
| Pool size (measured) | 200 clients, 4 CPUs, TPC-B-like, 4 PgBouncers: pool 4 3773 to 3873, best 8698 to 8823, 128 2972 to 2995, direct 1958 to 2225 |
| Pooler ceiling (measured) | one PgBouncer process: 43651 to 43810 select-only a second at pool 16; four: 61414 to 64173 |
| Transaction pooling | breaks `SET`, `LISTEN`, SQL `PREPARE`, session advisory locks; use `SET LOCAL` |
| Patroni | lease `ttl` 30, `loop_wait` 10, `retry_timeout` 10; primary demotes without the store |
| Fencing (measured) | never two primaries; isolated primary's last read-write answer 17.3 to 24.0 s after the cut |
| Partition (measured) | async: 839 to 981 acknowledged writes lost per client; `synchronous_mode`: 0, the commit hangs instead |
| Failover (measured) | switchover 1462 to 1475 ms without a primary; new primary 25.3 to 29.3 s after a crash, 24.7 to 31.4 s after an isolation |

## G5 Scaling Prometheus

| | |
|---|---|
| Models | federation (aggregates) · Thanos sidecar + object storage · remote write to Mimir / Thanos Receive / VictoriaMetrics |
| Remote write | WAL -> queue -> shards; full queue blocks WAL reading; 5xx retried, 4xx dropped; ~2 h before loss |
| Lab | 140 s outage: no gap, caught up in 7 s; over-limit tenant: 300 series kept, 4,040 failed, 0 retried |
| Lag | `highest_timestamp_in_seconds - queue_highest_sent_timestamp_seconds` |
| Tenancy | `X-Scope-OrgID`; per-tenant limits in runtime config |

## G9 eBPF-based observability

| | |
|---|---|
| How | uprobes (HTTP, TLS libraries, runtimes) + kprobes -> OTel metrics and traces, no code |
| Lab (OBI v1.0.0) | exact counts incl. HTTPS; `/items/<id>` -> `/items/*`; overhead in noise; ~400 MiB agent |
| Cannot see | business context, unsupported runtimes, function-level detail |
| Risk | privileged, host PID, node-wide, TLS plaintext |

## G13 Chaos engineering

| | |
|---|---|
| Method | steady state -> hypothesis -> fault -> try to disprove; blast radius; abort |
| Lab (Chaos Mesh 2.8.8) | pod-kill 1/3: 0% errors · +100 ms: p99 +~210 ms, load fell · +600 ms: abort at 10 s |
| Start with | instance, zone, slow dependency, DNS, disk, bad deploy |
| Approval | written plan, owner, error budget, tested abort, game days first |
