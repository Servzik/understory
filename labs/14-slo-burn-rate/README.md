# Lab: SLOs, error budgets and burn-rate alerts

**Status: tested.** `run-g1.sh` (4 checks) passed 4/4 on its second and third runs on 2026-11-24
(`prom/prometheus:v3.16.0`, Docker Desktop 29.9.3). Run 1 had two script bugs; see below.
**Time:** about 2 minutes to run, 40 minutes to read the output and try the break-it exercises.
**Teaches:** G1 and G2.

## Prerequisites

Docker and Python 3 (the handbook's `.venv` is used when present). No cluster: the lab generates seven days
of synthetic request counters at one sample a minute (seeded with a fixed value, so every run produces the
same data), backfills them into a Prometheus TSDB with `promtool tsdb create-blocks-from openmetrics`, starts
Prometheus on that TSDB, and evaluates expressions through its HTTP API. That replays days of alert
behaviour in seconds; the timestamps end at the current hour so the data falls inside Prometheus's default
15-day retention.

## Run it

```bash
bash labs/14-slo-burn-rate/run-g1.sh
KEEP=1 bash labs/14-slo-burn-rate/run-g1.sh   # keep Prometheus (container g1-prom) on http://localhost:9093
```

Each run works in `labs/14-slo-burn-rate/out/g1-DATE-TIME/` (ignored by Git), which keeps the generated
`data.om`, the TSDB, `truth.txt` (what was generated), the rules and the promtool tests.

| Section | What it does | Measured (runs 2 and 3) |
|---|---|---|
| 0. Setup | six scenarios at 10 requests a second with 0.05% background errors: `baseline`, `outage` (100% for 10 min), `fast` (2% for 2 h), `medium` (0.7% for 12 h), `slow` (0.2% for 2 days), and `lowtraffic` (about 10 requests an hour, one failure); incidents start at day 4 | 120,972 samples, 85 blocks |
| 1. Budget arithmetic | budgets per 30 and 7 days for 99% to 99.99% | 99.9%: 43.2 min, 25,920 failed requests at 10 rps |
| 2. SLI shapes | a 10-minute outage against a request-based and a time-based budget; a latency SLI at 300 ms with buckets at 0.25 and 0.5 s | 6.9% or 69.4% versus 23.1%; `le="0.25"` 0.806, `le="0.5"` 1.000, p99 0.487 s against a true 0.44 s |
| 3. Burn-rate alerts | range queries at one-minute steps for a naive 5m threshold, a single 1h window, two windows (1h and 5m), the page set and the ticket set | naive: 399 firing episodes on noise in six days, the others 0; page: outage at once, 20x after 40 min (1.96% spent), 7x after 306 min (4.97%), 2x never; ticket: 2x after 1,392 min (6.47%); outage cleared 57 min after with the 1h window alone, 2 min with 1h and 5m; low traffic 90x from one error |
| 4. promtool | first firing minute of a fast-burn alert with and without `for: 2m`, by testing each minute | minute 61 and 63; a test expecting minute 62 failed |

What the earlier run taught: **run 1** failed two checks on script bugs, a spacing mismatch in the
budget-table check and a parser that did not capture the "two windows" block; it also reported 0% budget
spent at detection because a one-minute `increase()` window over one-minute samples held a single sample,
so the budget spent is now computed from the raw counter values.

## Break it

See the break-it exercises in G1 and G2: a bucket at 300 ms, 4xx as errors, more background noise,
`for: 15m`, a minimum error count for the low-traffic service.

## What you should now be able to explain

- 99.9% as minutes and as requests, and why the same outage costs different amounts of each.
- Why a latency SLI needs a bucket at its threshold.
- Where 14.4x, 6x, 3x and 1x come from, and what each window in a burn-rate alert does.
- What burn-rate alerting misses, and how to test alert rules.
