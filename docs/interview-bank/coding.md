# Coding and scripting

Forty entries for infrastructure coding rounds: 33 problems, each with its clarifying questions, approach and
complexity, edge cases and the tested solution in `labs/22-coding`, and 7 short concept questions. Every solution
is run by `labs/22-coding/run-l.sh` (Python unittest, Go tests with the race detector, Bash tests). Practise by
writing the solution yourself first, then compare.

---

### CODE-01 Write a Bash script skeleton that cleans up its temporary files whatever happens.

`Bash · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Where must the output go? Can names contain spaces?

**Approach and complexity.** set -euo pipefail; mktemp -d; trap cleanup EXIT; write to a temp file then mv.

**Edge cases.** Missing arguments; a failing command mid-pipeline; Ctrl-C.

**Tested solution:** `labs/22-coding` (`safe.sh`). **Chapter:** [L2](../12-coding-rounds/02-bash.md).

</details>

### CODE-02 Print the 10 most frequent client IPs in an access log.

`Bash · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Which field? Ties? File or stdin?

**Approach and complexity.** awk '{print $1}' | sort | uniq -c | sort -k1,1nr -k2,2 | head; O(n log n).

**Edge cases.** Ties (deterministic order); empty input.

**Tested solution:** `labs/22-coding` (`topips.sh`). **Chapter:** [L2](../12-coding-rounds/02-bash.md).

</details>

### CODE-03 Retry a flaky command with exponential backoff in Bash.

`Bash · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Which exit codes are retryable? Maximum attempts?

**Approach and complexity.** Loop; run "$@"; on failure sleep and double; exit with the last status.

**Edge cases.** set -e would exit on the first failure; quoting of the command.

**Tested solution:** `labs/22-coding` (`retry.sh`). **Chapter:** [L2](../12-coding-rounds/02-bash.md).

</details>

### CODE-04 List files older than 7 days and larger than 100 MB, safely.

`Bash · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Delete or list? Follow symlinks?

**Approach and complexity.** find -type f -mtime +7 -size +100M -print0 | sort -z | xargs -0 -r.

**Edge cases.** Spaces and newlines in names; no matches.

**Tested solution:** `labs/22-coding` (`oldfiles.sh`). **Chapter:** [L2](../12-coding-rounds/02-bash.md).

</details>

### CODE-05 Run a command from Python with a timeout and capture its output.

`Python · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Is any input untrusted? What on timeout?

**Approach and complexity.** subprocess.run(list, capture_output, timeout); no shell.

**Edge cases.** Injection via a shell string; hung children.

**Tested solution:** `labs/22-coding` (`infra.run`). **Chapter:** [L3](../12-coding-rounds/03-python-infra.md).

</details>

### CODE-06 Update a config file so readers never see a partial file.

`Python · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Same filesystem? Durability needed?

**Approach and complexity.** Temp file in the same directory, fsync, os.replace.

**Edge cases.** Crash between write and rename; leftover temp file.

**Tested solution:** `labs/22-coding` (`infra.atomic_write`). **Chapter:** [L3](../12-coding-rounds/03-python-infra.md).

</details>

### CODE-07 Check 500 health endpoints concurrently and report status.

`Python · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Timeout per request? Concurrency limit?

**Approach and complexity.** ThreadPoolExecutor with bounded workers; per-request timeout; error strings, not exceptions.

**Edge cases.** Refused connections, timeouts, non-200.

**Tested solution:** `labs/22-coding` (`infra.check_urls`). **Chapter:** [L3](../12-coding-rounds/03-python-infra.md).

</details>

### CODE-08 Implement tail -f in Python.

`Python · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Start at the end or the beginning? Rotation?

**Approach and complexity.** Seek to end; read complete lines; reset on truncation.

**Edge cases.** Partial lines; truncation.

**Tested solution:** `labs/22-coding` (`infra.follow`). **Chapter:** [L3](../12-coding-rounds/03-python-infra.md).

</details>

### CODE-09 Write a Go HTTP server that finishes in-flight requests on SIGTERM.

`Go · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Grace period? Readiness?

**Approach and complexity.** signal.NotifyContext; srv.Shutdown(ctx with grace); ignore ErrServerClosed.

**Edge cases.** Requests longer than the grace; long-lived connections.

**Tested solution:** `labs/22-coding` (`go/infra Serve`). **Chapter:** [L4](../12-coding-rounds/04-go-infra.md).

</details>

### CODE-10 Bound an outbound HTTP call in Go to 100 ms.

`Go · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Per call or per request chain?

**Approach and complexity.** context.WithTimeout + NewRequestWithContext.

**Edge cases.** Leaked goroutines without deadlines.

**Tested solution:** `labs/22-coding` (`go/infra Fetch`). **Chapter:** [L4](../12-coding-rounds/04-go-infra.md).

</details>

### CODE-11 Wrap errors in Go so callers can still test the cause.

`Go · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Sentinel or typed error?

**Approach and complexity.** fmt.Errorf("...: %w", err); errors.Is / errors.As.

**Edge cases.** Comparing with == after wrapping.

**Tested solution:** `labs/22-coding` (`go/infra Lookup`). **Chapter:** [L4](../12-coding-rounds/04-go-infra.md).

</details>

### CODE-12 Summarise an access log: status counts, top paths, p95 latency.

`Python, Go · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Format? Malformed lines? Fits in memory?

**Approach and complexity.** One pass; Counter; sorted latencies, nearest-rank p95; count malformed.

**Edge cases.** Malformed lines; empty file; huge file (histogram).

**Tested solution:** `labs/22-coding` (`logs.summary / Summarize`). **Chapter:** [L5](../12-coding-rounds/05-log-parsing.md).

</details>

### CODE-13 Count 5xx errors per minute from a log.

`Python · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Time zone? Empty minutes shown?

**Approach and complexity.** Floor timestamps to the minute; map bucket -> count.

**Edge cases.** Time zones; minutes with no errors.

**Tested solution:** `labs/22-coding` (`logs.errors_per_minute`). **Chapter:** [L5](../12-coding-rounds/05-log-parsing.md).

</details>

### CODE-14 Merge 50 sorted per-host logs into one sorted stream.

`Python, Go · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Do they fit in memory?

**Approach and complexity.** Min-heap of the head of each stream; O(n log k).

**Edge cases.** Empty sources; equal timestamps.

**Tested solution:** `labs/22-coding` (`logs.merge_sorted / MergeSorted`). **Chapter:** [L5](../12-coding-rounds/05-log-parsing.md).

</details>

### CODE-15 Group structured log lines by request id.

`Python · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Lines without an id?

**Approach and complexity.** Parse key=value; dict of lists.

**Edge cases.** Missing id; repeated keys.

**Tested solution:** `labs/22-coding` (`logs.group_by_request`). **Chapter:** [L5](../12-coding-rounds/05-log-parsing.md).

</details>

### CODE-16 Process 10,000 items with at most 50 concurrent workers, stopping on the first error.

`Go, Python · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Keep order? Fail fast?

**Approach and complexity.** Fixed workers reading indexes from a channel; context cancelled on first error.

**Edge cases.** Early stop; ordering; goroutine count.

**Tested solution:** `labs/22-coding` (`conc.Map / pool_map`). **Chapter:** [L6](../12-coding-rounds/06-concurrency.md).

</details>

### CODE-17 Return the first successful response from several replicas (hedging).

`Go, Python · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Deadline? What if all fail?

**Approach and complexity.** Start all; buffered result channel; cancel the rest.

**Edge cases.** Leaked goroutines; all failing.

**Tested solution:** `labs/22-coding` (`conc.First / fan_out_first`). **Chapter:** [L6](../12-coding-rounds/06-concurrency.md).

</details>

### CODE-18 Why does a shared counter lose increments, and how do you fix it?

`Python, Go · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** How many writers?

**Approach and complexity.** Read-modify-write race; lock or atomic.

**Edge cases.** Detect with the race detector.

**Tested solution:** `labs/22-coding` (`conc.Counter`). **Chapter:** [L6](../12-coding-rounds/06-concurrency.md).

</details>

### CODE-19 Stop a set of workers cleanly.

`Python, Go · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** How fast must they stop?

**Approach and complexity.** A shared event or context checked between units of work.

**Edge cases.** Work that blocks without timeouts.

**Tested solution:** `labs/22-coding` (`conc.stop_workers / context`). **Chapter:** [L6](../12-coding-rounds/06-concurrency.md).

</details>

### CODE-20 Implement a token bucket rate limiter.

`Python, Go · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Burst? Thread safety? Testable clock?

**Approach and complexity.** Lazy refill from elapsed time, capped at burst; injected clock.

**Edge cases.** Long idle; concurrent callers.

**Tested solution:** `labs/22-coding` (`limits.TokenBucket`). **Chapter:** [L7](../12-coding-rounds/07-rate-limiter-lru.md).

</details>

### CODE-21 Implement a sliding-window rate limiter.

`Python, Go · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Exact or approximate? Memory?

**Approach and complexity.** Deque of timestamps; drop expired; O(limit) memory.

**Edge cases.** Boundary inclusivity.

**Tested solution:** `labs/22-coding` (`limits.SlidingWindowLog`). **Chapter:** [L7](../12-coding-rounds/07-rate-limiter-lru.md).

</details>

### CODE-22 Implement an LRU cache with O(1) operations.

`Python, Go · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Capacity zero? Concurrency?

**Approach and complexity.** Hash map + doubly linked list (OrderedDict, container/list).

**Edge cases.** Updating an existing key; eviction order.

**Tested solution:** `labs/22-coding` (`limits.LRU`). **Chapter:** [L7](../12-coding-rounds/07-rate-limiter-lru.md).

</details>

### CODE-23 Write retry with exponential backoff and jitter.

`Python, Go · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Which errors? Total deadline?

**Approach and complexity.** Full jitter: random in [0, min(cap, base*2^n)); retryable only; context-aware sleep.

**Edge cases.** Permanent errors; cap; deadline mid-sleep.

**Tested solution:** `labs/22-coding` (`retry.retry / retry.Do`). **Chapter:** [L8](../12-coding-rounds/08-scheduler-retries.md).

</details>

### CODE-24 Make a health check that does not flap.

`Python, Go · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Thresholds?

**Approach and complexity.** Down after fall failures, up after rise successes.

**Edge cases.** Alternating results.

**Tested solution:** `labs/22-coding` (`retry.HealthState / Health`). **Chapter:** [L8](../12-coding-rounds/08-scheduler-retries.md).

</details>

### CODE-25 Schedule jobs that run every N seconds and list the runs up to time T.

`Python · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Ties? Start times?

**Approach and complexity.** Heap of next-run times; O(r log j).

**Edge cases.** Simultaneous runs.

**Tested solution:** `labs/22-coding` (`retry.schedule`). **Chapter:** [L8](../12-coding-rounds/08-scheduler-retries.md).

</details>

### CODE-26 Fetch every item from a cursor-paginated API.

`Python, Go · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Page size limits? Changing data?

**Approach and complexity.** Loop until no next cursor.

**Edge cases.** Empty pages; restarts (checkpoint the cursor).

**Tested solution:** `labs/22-coding` (`apiclient.paginate / api.All`). **Chapter:** [L10](../12-coding-rounds/10-working-with-apis.md).

</details>

### CODE-27 Handle 429 responses correctly.

`Python, Go · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Retry-After format?

**Approach and complexity.** Wait Retry-After seconds, else backoff; retry only 429 and 503.

**Edge cases.** 404 must not retry.

**Tested solution:** `labs/22-coding` (`apiclient.call_with_429 / GetWithRetry`). **Chapter:** [L10](../12-coding-rounds/10-working-with-apis.md).

</details>

### CODE-28 Make a POST safe to retry.

`Python · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Does the server support idempotency keys?

**Approach and complexity.** One key per logical operation, reused on retries.

**Edge cases.** Lost responses; key scope (K2).

**Tested solution:** `labs/22-coding` (`apiclient.post_idempotent`). **Chapter:** [L10](../12-coding-rounds/10-working-with-apis.md).

</details>

### CODE-29 Find the first duplicate in a stream of ids.

`Python · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Memory limit?

**Approach and complexity.** Hash set, O(n).

**Edge cases.** Empty input; huge streams (Bloom filter, practice).

**Tested solution:** `labs/22-coding` (`patterns.first_duplicate`). **Chapter:** [L11](../12-coding-rounds/11-patterns.md).

</details>

### CODE-30 Top 10 endpoints by request count.

`Python · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Ties?

**Approach and complexity.** Counter then heap of size k, O(n log k).

**Edge cases.** k larger than n.

**Tested solution:** `labs/22-coding` (`patterns.top_k`). **Chapter:** [L11](../12-coding-rounds/11-patterns.md).

</details>

### CODE-31 Merge overlapping maintenance windows.

`Python, Go · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Touching windows merged?

**Approach and complexity.** Sort by start, extend the last.

**Edge cases.** Unsorted input; touching ends.

**Tested solution:** `labs/22-coding` (`patterns.merge_intervals / MergeIntervals`). **Chapter:** [L11](../12-coding-rounds/11-patterns.md).

</details>

### CODE-32 Order service start-up by dependencies; detect cycles.

`Python, Go · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Parallel start allowed?

**Approach and complexity.** Kahn's algorithm, O(V+E); report the cycle.

**Edge cases.** Cycles; isolated services; determinism.

**Tested solution:** `labs/22-coding` (`patterns.deploy_order / DeployOrder`). **Chapter:** [L11](../12-coding-rounds/11-patterns.md).

</details>

### CODE-33 Find the busiest 60-second window in sorted timestamps.

`Python, Go · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Inclusive window edges?

**Approach and complexity.** Two pointers, O(n).

**Edge cases.** Empty input; equal timestamps.

**Tested solution:** `labs/22-coding` (`patterns.max_in_window / MaxInWindow`). **Chapter:** [L11](../12-coding-rounds/11-patterns.md).

</details>

### CODE-34 What does set -euo pipefail do, and where does it not help?

`concept`

<details markdown="1"><summary>Answer</summary>

Exit on error, error on unset variables, fail pipelines on any failing stage; it does not cover failures in if/while conditions or && chains, and is not error handling.

**Chapter:** [L2](../12-coding-rounds/02-bash.md).

</details>

### CODE-35 Threads, processes or asyncio in Python for infrastructure scripts?

`concept`

<details markdown="1"><summary>Answer</summary>

Threads or asyncio for I/O-bound work with bounded concurrency; processes for CPU-bound work because of the GIL.

**Chapter:** [L3](../12-coding-rounds/03-python-infra.md).

</details>

### CODE-36 How do you avoid goroutine leaks?

`concept`

<details markdown="1"><summary>Answer</summary>

Every goroutine has a way to exit: context cancellation, buffered channels for results nobody may read, timeouts on blocking calls.

**Chapter:** [L6](../12-coding-rounds/06-concurrency.md).

</details>

### CODE-37 How do you test time-based code without sleeping?

`concept`

<details markdown="1"><summary>Answer</summary>

Inject the clock and the sleep; tests set the time directly.

**Chapter:** [L7](../12-coding-rounds/07-rate-limiter-lru.md).

</details>

### CODE-38 Why can't you average percentiles across hosts?

`concept`

<details markdown="1"><summary>Answer</summary>

Percentiles are not linear; merge histograms or raw values instead (A18).

**Chapter:** [L5](../12-coding-rounds/05-log-parsing.md).

</details>

### CODE-39 How do you find a data race in Go?

`concept`

<details markdown="1"><summary>Answer</summary>

go test -race (needs cgo and a C compiler); design to avoid shared mutable state.

**Chapter:** [L6](../12-coding-rounds/06-concurrency.md).

</details>

### CODE-40 What do interviewers score in an infrastructure coding round?

`concept`

<details markdown="1"><summary>Answer</summary>

Working code, edge cases, clarity, tests, and production judgement: timeouts, retries, memory, concurrency.

**Chapter:** [L1](../12-coding-rounds/01-how-coding-rounds-work.md).

</details>

### CODE-41 Detect unusual latency in a stream of samples.

`Python · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** One stream or many? How fast must it fire?

**Approach and complexity.** Median and MAD of recent normal samples; several unusual samples in a row; O(window) per sample.

**Edge cases.** An incident must not become the baseline; a lasting change must; a flat baseline.

**Tested solution:** `labs/22-coding` (`reliability.LatencyAnomaly`). **Chapter:** [L12](../12-coding-rounds/12-reliability-exercises.md).

</details>

### CODE-42 Monitor a host's CPU and memory without libraries.

`Python · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Host or container? How often?

**Approach and complexity.** CPU from the difference between two `/proc/stat` reads; memory from `MemAvailable`; alert after several ticks.

**Edge cases.** First read, no time between reads, guest time counted twice.

**Tested solution:** `labs/22-coding` (`reliability.HostMonitor`). **Chapter:** [L12](../12-coding-rounds/12-reliability-exercises.md).

</details>

### CODE-43 Monitor the health of 500 workers and report changes.

`Python · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** What does healthy mean? How many probes at once?

**Approach and complexity.** A fixed thread pool, a timeout per probe, rise and fall thresholds; O(n) probes per round.

**Edge cases.** A probe that raises; all workers failing together.

**Tested solution:** `labs/22-coding` (`reliability.WorkerMonitor`). **Chapter:** [L12](../12-coding-rounds/12-reliability-exercises.md).

</details>

### CODE-44 Find the failed worker of a hung distributed job from its heartbeats.

`Python · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** What do heartbeats carry?

**Approach and complexity.** Missing, then silent, then not in the collective where the others wait, then nobody; O(n).

**Edge cases.** A stuck worker with a fresh heartbeat; everybody waiting.

**Tested solution:** `labs/22-coding` (`reliability.find_failed_workers`). **Chapter:** [L12](../12-coding-rounds/12-reliability-exercises.md).

</details>

### CODE-45 Write a checkpoint recovery controller.

`Python · problem`

<details markdown="1"><summary>Approach</summary>

**Clarify.** Who classifies failures? How many restarts?

**Approach and complexity.** Newest valid checkpoint, exclude bad nodes, back off, reset on progress, stop on the same error at the same step.

**Edge cases.** No valid checkpoint; infrastructure failures must not use up the owner's budget.

**Tested solution:** `labs/22-coding` (`reliability.RecoveryController`). **Chapter:** [L12](../12-coding-rounds/12-reliability-exercises.md).

</details>
