# Lab 22: coding and scripting rounds

**Status: tested.** `run-l.sh` passed 7/7 twice on 2026-12-20: 64 Python tests (unittest, Python 3.14.3), the Go module
(Go 1.27.4: gofmt clean, `go vet` clean, 7 packages pass `go test`, and the race detector on all 7 in
`golang:1.27.4-alpine` with gcc added, one package at a time), and 9 Bash tests (GNU bash 5.3). **Time:** about 2
minutes (most of it the race detector's container). Needs bash, Python 3 and Go; Docker for the race detector only.

```bash
bash labs/22-coding/run-l.sh
cd labs/22-coding/py && python -m unittest -v test_all
cd labs/22-coding/go && go test ./...
bash labs/22-coding/bash/test_bash.sh
```

| Folder | Chapter | Contents |
|---|---|---|
| `bash/` | L2 | `safe.sh`, `topips.sh`, `retry.sh`, `oldfiles.sh`, `test_bash.sh` |
| `py/` | L3, L5 to L8, L10 to L12 | `infra.py`, `logs.py`, `conc.py`, `limits.py`, `retry.py`, `apiclient.py`, `patterns.py`, `reliability.py` (L12), `test_all.py` |
| `go/` | L4 to L8, L10, L11 | packages `infra`, `logs`, `conc`, `limits`, `retry`, `api`, `patterns`, each with tests |

Standard libraries only: no third-party packages, so nothing is downloaded. L9 (a Kubernetes controller with
controller-runtime) is planned and not here.

### What the earlier runs taught (Part L)

- `go test -race` needs cgo and a C compiler, which this machine does not have; the race detector runs in a golang
  container with gcc installed. The compiler in that image crashed intermittently (SIGSEGV while building the
  standard library's `vendor/golang.org/x/net/idna`), with or without `-p 1` and with 13 GB of memory free; it is a
  toolchain crash, not a test failure. `run-l.sh` retries only such `[build failed]` results, up to three times with a
  shared build cache, prints the attempt number, and never retries a data race or a failing test. The last two full
  runs passed on the first attempt.
- The L5 chapter's advice to check `bufio.Scanner.Err()` was not followed by the first version of the Go code; a test
  with a 2 MiB line now shows `bufio.ErrTooLong` is reported.
