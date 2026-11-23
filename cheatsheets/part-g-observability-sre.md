# Part G cheat sheet: Observability and SRE

One screen per chapter, written with the chapters. Figures marked measured come from the labs.

## G1 SLIs, SLOs, SLAs and error budgets

**The 60-second version.** SLI = good events / valid events, measured where users feel it. SLO = target
over a window. Budget = 1 - SLO: 99.9% is 43.2 minutes or 0.1% of requests per 30 days. Request-based
budgets follow user impact. Latency SLIs need a histogram bucket at the threshold. An error-budget policy
decides what happens when the budget runs out. Never 100%.

| | |
|---|---|
| Budgets, 30 days | 99% 432 min; 99.5% 216; 99.9% 43.2; 99.95% 21.6; 99.99% 4.3 |
| Request versus time (computed) | 10-minute outage: 6.9% (quiet) or 69.4% (peak) of a request budget; 23.1% of a time budget |
| Latency buckets (measured) | no 300 ms bucket: 0.806 with `le="0.25"`, 1.000 with `le="0.5"`; p99 0.487 s against a true 0.44 s |
| SLI types | availability, latency, quality; freshness, correctness, coverage; durability |

```promql
sum(rate(http_requests_total{code!~"5.."}[30d])) / sum(rate(http_requests_total[30d]))     # availability SLI
sum(rate(req_seconds_bucket{le="0.3"}[30d])) / sum(rate(req_seconds_count[30d]))            # latency SLI at 300 ms
```

## G2 Burn-rate alerting

**The 60-second version.** Burn rate = error ratio / budget. Page when an hour spends 2% (14.4x) or six hours
5% (6x), each with a short window a twelfth as long; ticket for 10% in a day (3x) or three days (1x). The long
window gives evidence, the short one makes the alert clear. Low-traffic services need probes or minimum
counts. Test rules with promtool.

| | |
|---|---|
| Noise (measured) | naive 5m threshold: 399 episodes in six normal days; multi-window: 0 |
| Detection (measured) | 20x: 40 min, 1.96% spent; 7x: 306 min, 4.97%; 2x: ticket after 1,392 min |
| Reset (measured) | after a 10-minute outage: 1h window alone 57 min, 1h and 5m 2 min |
| Low traffic (measured) | one error in about 12 requests: 90x |
| promtool (measured) | fired at minute 61; with `for: 2m` at 63 |

```promql
( slo:error_ratio:rate1h > 14.4 * 0.001 and slo:error_ratio:rate5m > 14.4 * 0.001 )
or ( slo:error_ratio:rate6h > 6 * 0.001 and slo:error_ratio:rate30m > 6 * 0.001 )
```
