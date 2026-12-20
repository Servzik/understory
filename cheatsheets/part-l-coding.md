# Part L cheat sheet: coding and scripting rounds

Written: L1 to L12. Every solution is tested in `labs/22-coding`.

| | |
|---|---|
| Steps | clarify -> approach + complexity -> agree -> code aloud -> test edge cases -> production concerns |
| Bash | `set -euo pipefail`; `trap cleanup EXIT`; quote; `-print0`/`-z`/`xargs -0 -r` |
| Python | `subprocess.run([...], timeout=)`; temp + `os.replace`; ThreadPoolExecutor bounded |
| Go | `signal.NotifyContext` + `Shutdown`; `context.WithTimeout`; `%w`, `errors.Is/As`; check `Scanner.Err()` |
| Concurrency | fixed pool; buffered results; cancel on first error; `-race` (needs cgo) |
| Limits | token bucket (lazy refill, cap); window log; LRU = map + list |
| Retry | retryable only; full jitter; cap; context-aware sleep; Retry-After |
| APIs | cursors; 429/503 only; idempotency key reused |
| Patterns | hash set O(n); heap O(n log k); intervals O(n log n); Kahn O(V+E); two pointers O(n) |
| Reliability (L12) | median + MAD; CPU = difference of two reads; report changes; suspect = not in the collective; stop on the same step twice |
