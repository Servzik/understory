# L8 Scheduler, health checks and retries with backoff and jitter

**Reading time:** 20 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [G14](../07-observability-sre/14-reliability-patterns.md) (retries, measured).

**Progress**

- [ ] I can write retry with exponential backoff, full jitter, a cap, and retryable-only errors
- [ ] I can make retries stop when a context or deadline ends
- [ ] I can implement rise/fall hysteresis for health checks
- [ ] I can write an interval scheduler with a heap

## Why this exists

Retry loops are everywhere in infrastructure code, and naive ones cause outages: retrying non-retryable errors,
retrying in lockstep, retrying forever. G14 measured a retry storm. This chapter is the code that avoids one, plus two
neighbours, health-check hysteresis and a small scheduler.

## How it actually works

### Python

```python
--8<-- "labs/22-coding/py/retry.py"
```

### Go

```go
--8<-- "labs/22-coding/go/retry/retry.go"
```

### Notes

- **Full jitter**: sleep a random time between 0 and min(cap, base x 2^n). Spreading retries avoids synchronised
  waves. The tests inject the random source and sleep, check the sequence (0.1 s, then 0.2 s) and the cap (5 s).
- **Retryable only**: a 400 is not retried; the tests check one call for a permanent error.
- **Deadlines**: the Go version returns as soon as the context ends, mid-sleep; the test checks it returns within a
  second with a 50 ms deadline and 1 s backoff.
- **Hysteresis**: down after `fall` consecutive failures, up after `rise` successes, like HAProxy's `fall` and `rise`
  (A15). One blip does not flap.
- **Scheduler**: a heap of next-run times, O(log j) per run; ties ordered by name so output is deterministic.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Outage made worse by clients | Retries without backoff or jitter | Exponential backoff with full jitter, cap |
| Retrying a 400 forever | No retryable classification | Retry only transient errors |
| Work continues after the caller left | Sleep ignores the deadline | Context-aware sleep |
| Targets flapping in and out | No hysteresis | rise/fall thresholds |

## Interview section

**Q. Write retry with backoff for an HTTP client.** Classify errors (timeouts, 429, 503 retryable; 4xx not); use
exponential backoff with full jitter and a cap; bound attempts and total time with a deadline; honour Retry-After
([L10](10-working-with-apis.md)); retry at one layer only (G14). **Follow-up**: why jitter? Without it, clients that
failed together retry together.

## Self-check

1. What is "full jitter"?
2. Why retry at only one layer?

<details markdown="1"><summary>Answers</summary>

1. Sleep a uniformly random time between zero and the exponential backoff, capped.
2. Retries multiply across layers: three layers of three attempts is 27 calls for one request.

</details>

## Sources

- AWS Architecture Blog: Exponential Backoff And Jitter. <https://aws.amazon.com/blogs/architecture/exponential-backoff-and-jitter/>
- Handbook: [G14](../07-observability-sre/14-reliability-patterns.md), [A15](../01-foundations/15-load-balancing.md).
- Lab: `labs/22-coding/py/retry.py`, `labs/22-coding/go/retry`.
