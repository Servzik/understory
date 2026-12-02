# L11 The algorithm patterns that really appear

**Reading time:** 20 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [L1](01-how-coding-rounds-work.md).

**Progress**

- [ ] For each pattern I can name an infrastructure problem it solves and its complexity
- [ ] I can write a topological sort that reports the cycle
- [ ] I ran the tests

## Why this exists

Infrastructure loops use a handful of data-structure and algorithm patterns, usually dressed as operations problems:
dependency order (graphs), top consumers (heaps), maintenance windows (intervals), bursts (sliding windows) and
duplicates (hash maps) (practice). Know these five well rather than many poorly.

## Mental model

```text
 hash map / set   duplicates, counts, lookups            O(n)
 heap             top k, merging sorted streams          O(n log k)
 intervals        sort by start, merge overlaps          O(n log n)
 graph            dependency order, cycle detection      O(V + E) (Kahn's algorithm)
 sliding window   most events in any window, rate        O(n) with two pointers
```

## How it actually works

### Python

```python
--8<-- "labs/22-coding/py/patterns.py"
```

### Go

```go
--8<-- "labs/22-coding/go/patterns/patterns.go"
```

### Notes

- **Deploy order** is Kahn's algorithm: start with services that need nothing, remove them, repeat. If anything is
  left, it is in or behind a cycle; the error names those services (the tests check `a, b, c` for a three-cycle).
  Sorting ties makes the output deterministic, which interviewers and tests both like.
- **Intervals** touching at an end are merged (`[5, 8]` and `[8, 9]` become `[5, 9]`); ask which the problem wants.
- **Sliding window**: the right pointer advances; the left catches up while the window is too wide.

## Interview section

**Q. Services declare dependencies; print a start order or report a cycle.** Kahn's algorithm, O(V + E), deterministic
ties, the cycle's members in the error. **Follow-up**: start independent services in parallel? Process the ready set
in waves: each wave can start together.

## Self-check

1. How do you detect a cycle with Kahn's algorithm?
2. What is the complexity of top-k with a heap?

<details markdown="1"><summary>Answers</summary>

1. Nodes left with in-degree above zero after the queue empties are in or behind a cycle.
2. O(n log k) time, O(k) memory.

</details>

## Sources

- Python documentation: heapq. Go documentation: slices, sort. <https://docs.python.org/3/library/heapq.html>,
  <https://pkg.go.dev/slices>
- Lab: `labs/22-coding/py/patterns.py`, `labs/22-coding/go/patterns`.
