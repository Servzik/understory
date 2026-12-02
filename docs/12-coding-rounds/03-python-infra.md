# L3 Python for infrastructure

**Reading time:** 20 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [L1](01-how-coding-rounds-work.md).

**Progress**

- [ ] I can run a subprocess safely (no shell, timeout, captured output) and explain why
- [ ] I can write a file atomically and explain what "atomic" buys
- [ ] I can check many endpoints concurrently with bounded workers and timeouts
- [ ] I read `labs/22-coding/py/infra.py` and its tests, and ran them

## Why this exists

Python is the default language for infrastructure scripting rounds: run commands, touch files, call HTTP endpoints, do
it concurrently, and test it. The four problems below cover those, using only the standard library. Each is tested in
`labs/22-coding/py/test_all.py` (the `TestInfra` cases pass, including a shell-injection check, a timeout, and
`tail -f` across a partial line).

## How it actually works

### The code

```python
--8<-- "labs/22-coding/py/infra.py"
```

### Notes per problem

- **Subprocess.** Pass a list, never a shell string, so arguments cannot inject commands. The test passes
  `"a; echo pwned"` and gets it back literally. Always set a timeout; a hung child otherwise hangs your script.
- **Atomic write.** Write a temporary file in the same directory, `fsync` it, then `os.replace` over the target.
  Readers see the old file or the new one, never half of it. The temporary file must be on the same filesystem for
  the rename to be atomic.
- **Concurrent checks.** Threads suit I/O-bound work; a pool bounds concurrency; each request has its own timeout. The
  test checks a 200, a 503, a request slower than the timeout, and a refused connection.
- **Follow a file.** Remember the position, wait for a complete line, and start again from the top if the file
  shrinks (rotation by truncation). The test writes a line in two pieces and checks it arrives whole.

### Tests

The relevant tests are `TestInfra` in `labs/22-coding/py/test_all.py`; run with `python -m unittest test_all` in that
folder, or `run-l.sh`.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Command injection | `shell=True` with user input | Argument lists, no shell |
| Script hangs forever | No subprocess or HTTP timeout | Timeouts everywhere |
| Readers see a half-written config | Writing in place | Temporary file and `os.replace` |
| Thousands of threads | Unbounded concurrency | A pool with `max_workers` |

## Interview section

**Q. Threads, processes or asyncio for checking 500 URLs?** I/O-bound work: threads or asyncio, bounded. Processes are
for CPU-bound work, because of the GIL. **Follow-up**: how do you stop one slow endpoint delaying the whole run? A
per-request timeout, plus an overall deadline.

## Self-check

1. Why must the temporary file be in the same directory as the target?
2. What does the URL checker return for a refused connection?

<details markdown="1"><summary>Answers</summary>

1. A rename is atomic only within one filesystem.
2. An "error: ..." string with the exception type, not an exception.

</details>

## Sources

- Python documentation: subprocess (`run`, `timeout`), os (`replace`, `fsync`), concurrent.futures.
  <https://docs.python.org/3/library/subprocess.html>, <https://docs.python.org/3/library/os.html>,
  <https://docs.python.org/3/library/concurrent.futures.html>
- Lab: `labs/22-coding/py/infra.py`, `test_all.py`.
