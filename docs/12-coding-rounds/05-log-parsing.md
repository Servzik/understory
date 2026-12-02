# L5 Log parsing and text processing

**Reading time:** 20 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [L1](01-how-coding-rounds-work.md).

**Progress**

- [ ] I can parse an access log in one pass, counting malformed lines instead of crashing
- [ ] I can compute a percentile correctly and say its memory cost
- [ ] I can merge k sorted logs with a heap and state the complexity
- [ ] I ran the Python and Go versions' tests

## Why this exists

"Here is a log file; tell me X" is the most common infrastructure coding prompt (practice). It tests parsing with
regular expressions, streaming large input, counting, percentiles, time bucketing, and merging sources. The solutions
are in Python (`labs/22-coding/py/logs.py`) and Go (`labs/22-coding/go/logs`), tested on the same sample with a
malformed line.

## Mental model

```text
 one pass       stream lines (do not read the whole file); parse; count malformed
 counting       hash maps (Counter / map); top-k from the counts
 percentiles    sort the values (O(n) memory) or keep a histogram (bounded memory, approximate)
 time buckets   floor timestamps to the minute; map bucket -> count
 merging        k sorted inputs: a min-heap of the next line from each, O(n log k)
```

## How it actually works

### Python

```python
--8<-- "labs/22-coding/py/logs.py"
```

### Go

```go
--8<-- "labs/22-coding/go/logs/logs.go"
```

### Notes

- **Clarify first**: the exact format (combined log plus request time here), time zones, what counts as an error, and
  whether the file fits in memory.
- **Malformed lines** are counted, not fatal: real logs contain them.
- **Percentile**: nearest rank, ceil(0.95 n). The test's p95 over four values is the largest, 1.5 s. Holding every
  latency costs O(n) memory; for huge logs, use a histogram (as Prometheus does) and accept approximation.
- **Go's scanner** has a default 64 KiB line limit; the code raises it, since a long line would otherwise stop the
  scan silently with `bufio.ErrTooLong` from `Err()`.
- **Merging** k sorted per-host logs is a heap problem, O(n log k), and streams lazily in Python (`heapq.merge`).

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Script dies on line 3 million | A malformed line raises | Count and skip |
| Out of memory on a 50 GB log | Reading the whole file | Stream lines |
| Go scan stops early, no error printed | Line over the scanner's buffer; `Err()` not checked | Larger buffer; check `Err()` |
| Wrong p95 | Averaging percentiles or off-by-one rank | Nearest rank on sorted values, or histograms |

## Interview section

**Q. Find the p99 latency per endpoint in a 100 GB log.** Stream it, parse, and keep a histogram per endpoint (fixed
buckets) instead of every value; compute p99 from the cumulative counts. Exact percentiles need all the values, or
several passes. **Follow-up**: across 50 hosts? Merge the histograms; never average per-host percentiles (A18).

## Self-check

1. Why count malformed lines instead of raising?
2. What is the complexity of merging k sorted files with n lines in total?

<details markdown="1"><summary>Answers</summary>

1. Real logs contain them; crashing loses the answer for the rest of the file.
2. O(n log k) time, O(k) memory.

</details>

## Sources

- Python documentation: re, collections.Counter, heapq.merge. Go documentation: bufio.Scanner (`Buffer`, `Err`),
  container/heap. <https://docs.python.org/3/library/heapq.html>, <https://pkg.go.dev/bufio#Scanner>
- Handbook: [A18](../01-foundations/18-numbers.md) (percentiles do not average).
- Lab: `labs/22-coding/py/logs.py`, `labs/22-coding/go/logs`.
