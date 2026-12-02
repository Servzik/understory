# L1 How infrastructure coding rounds work

**Reading time:** 15 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [N3](../14-interview-ops/03-unknown-questions-thinking-aloud.md) (thinking aloud).

**Progress**

- [ ] I know the three kinds of coding round infrastructure roles use, and practised one of each
- [ ] I follow the same steps every time: clarify, approach, agree, code, test, discuss
- [ ] I ran `labs/22-coding/run-l.sh` and read every solution and its tests

## Why this exists

Infrastructure coding rounds are rarely about clever algorithms. They ask for practical code: parse a log, call an API
with retries, run tasks concurrently, write a rate limiter, order dependencies. They score whether the code works,
handles the edge cases production throws at it, is readable, and is tested (practice). Every solution in Part L is real
code in `labs/22-coding`, in Python and Go (Bash for L2), with tests that `run-l.sh` runs. Nothing on these pages is
untested.

## Mental model

```text
 kinds of round   practical scripting (Bash or Python: logs, files, processes, APIs)
                  data structures in a systems setting (rate limiter, LRU, scheduler, topological order)
                  concurrency (worker pools, cancellation, races), often in Go
 the steps        clarify (2-3 questions) -> approach + complexity -> agree -> code while narrating ->
                  test with examples and edge cases -> discuss production concerns
 scored on        working code, edge cases, clarity, tests, and the production judgement around it (practice)
```

## How it actually works

### The steps (documentation, practice)

The Tech Interview Handbook's coding guidance applies directly: ask clarifying questions and paraphrase the problem;
explain approaches with trade-offs and complexity; agree before coding; talk while coding; then test. For
infrastructure rounds, add a last step: what changes in production. That means timeouts, retries, memory for large
inputs, concurrency safety, logging, and how you would test it in CI.

### Clarifying questions that recur (practice)

- Input size: does it fit in memory, or must it stream?
- Malformed input: skip, count, or fail?
- Ordering: are inputs sorted? Must output be deterministic?
- Concurrency: will this be called from several threads or goroutines?
- Failure: what happens on timeout, partial failure, or retry?
- Time: can I inject the clock so it can be tested?

### The problems in this part

| Chapter | Problems | Code |
|---|---|---|
| [L2](02-bash.md) | safe script skeleton, top IPs, retry with backoff, old large files | `bash/*.sh` |
| [L3](03-python-infra.md) | subprocess with timeout, atomic write, concurrent URL checks, tail -f | `py/infra.py` |
| [L4](04-go-infra.md) | graceful HTTP shutdown, context deadlines, error wrapping | `go/infra` |
| [L5](05-log-parsing.md) | log summary with p95, errors per minute, k-way merge, group by request | `py/logs.py`, `go/logs` |
| [L6](06-concurrency.md) | bounded pool, first result wins, thread-safe counter, cancellation | `py/conc.py`, `go/conc` |
| [L7](07-rate-limiter-lru.md) | token bucket, sliding window, LRU | `py/limits.py`, `go/limits` |
| [L8](08-scheduler-retries.md) | retry with backoff and jitter, health hysteresis, interval scheduler | `py/retry.py`, `go/retry` |
| L9 | a Kubernetes controller (planned) | none yet |
| [L10](10-working-with-apis.md) | pagination, 429 with Retry-After, idempotent POST | `py/apiclient.py`, `go/api` |
| [L11](11-patterns.md) | hash set, heap, intervals, topological sort, sliding window | `py/patterns.py`, `go/patterns` |

## Hands-on

```bash
bash labs/22-coding/run-l.sh       # Python, Go (with the race detector in a container if Docker runs), Bash
```

The lab's last runs (2026-12-02): 32 Python tests, 7 Go packages passing `go vet`, tests and the race detector, and
9 Bash tests.

## Self-check

1. What extra step do infrastructure coding rounds add after testing?
2. Why inject the clock into time-based code?

<details markdown="1"><summary>Answers</summary>

1. Production concerns: timeouts, retries, memory, concurrency, logging, testing in CI.
2. So tests are deterministic and fast; they set the time instead of sleeping.

</details>

## Sources

- Tech Interview Handbook: coding interview cheatsheet. <https://www.techinterviewhandbook.org/coding-interview-cheatsheet/>
- Lab: `labs/22-coding` and `run-l.sh`.
