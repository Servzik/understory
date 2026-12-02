# L7 Rate limiter and LRU cache

**Reading time:** 20 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [L1](01-how-coding-rounds-work.md); [K9](../11-system-design/09-rate-limiter-api-gateway.md) for the
system design side.

**Progress**

- [ ] I can implement a token bucket with an injected clock and test it without sleeping
- [ ] I can implement a sliding-window log and say its memory cost
- [ ] I can implement an LRU with O(1) get and put in Python and Go
- [ ] I ran both languages' tests

## Why this exists

The rate limiter and the LRU cache are the most-asked data-structure problems in infrastructure loops (practice).
Both need careful edge cases and a testable clock. K9 measured where a limiter's counter should live across replicas;
this chapter is the code inside one process.

## How it actually works

### Python

```python
--8<-- "labs/22-coding/py/limits.py"
```

### Go

```go
--8<-- "labs/22-coding/go/limits/limits.go"
```

### Notes

- **Token bucket**: refill lazily on each call from elapsed time, capped at the burst. O(1) time and memory. The tests
  set a fake clock: three allowed from a full bucket, one more after 0.5 s at 2 a second, and never more than the burst
  after a long gap.
- **Sliding-window log**: exact; memory is O(limit) per key. Expire entries at exactly the window boundary and decide
  whether the boundary is inclusive. The tests pin it: an event at t = 10 is allowed again when the window is 10.
- **LRU**: a hash map to nodes of a doubly linked list. Python's `OrderedDict` provides both; Go uses `container/list`.
  The Go version is locked and tested from 8 goroutines under the race detector.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Tests sleep and flake | Real clock | Inject the clock |
| Bucket allows a huge burst after idle | Refill not capped | `min(burst, ...)` |
| LRU eviction O(n) | List scan to find the oldest | Linked list plus map |
| Corrupted LRU under load | Unsynchronised map and list | One mutex around both |

## Interview section

**Q. Token bucket or sliding window?** The bucket is O(1) and allows controlled bursts. The window log is exact but
uses memory per request. A sliding-window counter (two fixed windows, weighted) is a common approximation between the
two (practice). **Follow-up**: across replicas? A shared store, or split limits ([K9](../11-system-design/09-rate-limiter-api-gateway.md)).

## Self-check

1. What two structures make LRU O(1)?
2. Why must the token refill be capped?

<details markdown="1"><summary>Answers</summary>

1. A hash map from key to node, and a doubly linked list in recency order.
2. Otherwise a long idle period accumulates an unbounded burst.

</details>

## Sources

- Python documentation: collections.OrderedDict (`move_to_end`, `popitem`). Go documentation: container/list.
  <https://docs.python.org/3/library/collections.html#collections.OrderedDict>, <https://pkg.go.dev/container/list>
- Lab: `labs/22-coding/py/limits.py`, `labs/22-coding/go/limits`.
