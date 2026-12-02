# L6 Concurrency: worker pools, fan-out, cancellation, races

**Reading time:** 20 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [L3](03-python-infra.md), [L4](04-go-infra.md).

**Progress**

- [ ] I can write a bounded worker pool that keeps result order and stops on the first error
- [ ] I can return the first successful result and cancel the rest
- [ ] I can explain a lost update and fix it
- [ ] I ran the tests, including Go's race detector

## Why this exists

Concurrency questions check whether you can run work in parallel without unbounded goroutines or threads, leaked
work, lost updates or deadlocks. The Go versions are tested under the race detector (`go test -race`, run by
`run-l.sh` in a golang container because it needs cgo).

## How it actually works

### Go

```go
--8<-- "labs/22-coding/go/conc/conc.go"
```

### Python

```python
--8<-- "labs/22-coding/py/conc.py"
```

### Notes

- **Bounded pool.** A fixed number of workers read job indexes from a channel; results go into a slice by index, so
  order is kept without locking (each index is written once). The first error cancels the context, and the feeder
  stops sending. The test checks no more than 3 run at once, and that work stops early after an error.
- **First result wins.** Hedged requests ([G14](../07-observability-sre/14-reliability-patterns.md)): start several,
  take the first success, cancel the rest. The result channel is buffered so the losers can send and exit without
  blocking: an unbuffered channel here leaks goroutines.
- **Lost updates.** `n += 1` is read, add, write; two threads can read the same value. The Python test runs 8 threads
  of 10,000 increments behind a lock and gets exactly 80,000.
- **Cancellation.** Workers check a context or event between units of work. Python threads cannot be killed, so the
  work itself must honour timeouts.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Memory grows with input size | A goroutine per item | A fixed pool |
| Goroutine leak after returning early | Unbuffered result channel with no receiver | Buffered channel, or cancel and drain |
| Counts slightly low under load | Unsynchronised read-modify-write | Lock or atomic |
| Work continues after the caller gave up | No cancellation checks | Pass and check a context |

## Interview section

**Q. Fetch 10,000 URLs with at most 50 in flight and stop on the first fatal error.** A pool of 50 workers fed by a
channel, a context cancelled on the first fatal error, results by index; per-request timeouts. **Follow-up**: how do
you find a data race? `go test -race`, which needs cgo.

## Self-check

1. Why is the result channel in `First` buffered?
2. How does `Map` keep results in input order without a lock?

<details markdown="1"><summary>Answers</summary>

1. So goroutines that finish after the winner can send and exit; otherwise they block forever (a leak).
2. Each worker writes only `out[i]` for its own index; no two goroutines write the same element.

</details>

## Sources

- Go documentation: context; the Go race detector. <https://pkg.go.dev/context>, <https://go.dev/doc/articles/race_detector>
- Python documentation: concurrent.futures, threading. <https://docs.python.org/3/library/concurrent.futures.html>
- Lab: `labs/22-coding/go/conc`, `labs/22-coding/py/conc.py`.
