# L4 Go for infrastructure

**Reading time:** 20 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [L1](01-how-coding-rounds-work.md).

**Progress**

- [ ] I can write an HTTP server that finishes in-flight requests on SIGTERM
- [ ] I can bound any call with a context deadline and test that it returns in time
- [ ] I can wrap errors and test them with `errors.Is` and `errors.As`
- [ ] I ran `go test ./...` in `labs/22-coding/go`

## Why this exists

Go is the language of most infrastructure tooling (Kubernetes, Prometheus, Terraform), and Go rounds test the
idioms: contexts for cancellation, graceful shutdown, error wrapping, goroutines and channels ([L6](06-concurrency.md)).
The code below uses only the standard library and is tested in `labs/22-coding/go/infra`, also under the race
detector.

## How it actually works

### The code

```go
--8<-- "labs/22-coding/go/infra/infra.go"
```

### The tests

```go
--8<-- "labs/22-coding/go/infra/infra_test.go"
```

### Notes

- **Graceful shutdown.** `Shutdown` stops accepting, waits for active requests up to the grace context, then returns;
  `Serve` then returns `http.ErrServerClosed`, which is not an error. The test starts a 300 ms request, cancels the
  context during it, and checks the request completes and the listener is closed. This is the code side of C8's
  graceful-shutdown measurements ([C8](../03-kubernetes/08-kubelet.md)).
- **Context deadlines.** `NewRequestWithContext` makes the client abandon the call when the context ends; the test
  checks a 2-second handler returns `context.DeadlineExceeded` within a second.
- **Error wrapping.** `%w` keeps the cause; `errors.Is` matches sentinels through wraps; `errors.As` extracts typed
  errors.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Requests cut off on deploy | `ListenAndServe` exits without `Shutdown` | Signal context plus `Shutdown` with a grace period |
| Goroutines pile up | Calls without deadlines | Contexts with timeouts on every outbound call |
| `err == ErrNotFound` false after wrapping | Comparing instead of `errors.Is` | `errors.Is` and `errors.As` |

## Interview section

**Q. How do you make a Go service shut down cleanly in Kubernetes?** `signal.NotifyContext` for SIGTERM, stop
accepting, `Shutdown` with a grace shorter than `terminationGracePeriodSeconds`, and fail readiness first so the
endpoint is removed. **Follow-up**: what about long-lived connections? Close or drain them explicitly
([K8](../11-system-design/08-global-load-balancing.md)).

## Self-check

1. Which error does `Serve` return after a successful `Shutdown`?
2. How does an HTTP client call honour a context deadline?

<details markdown="1"><summary>Answers</summary>

1. `http.ErrServerClosed`.
2. The request is built with `http.NewRequestWithContext`; the transport aborts when the context ends.

</details>

## Sources

- Go standard library documentation: net/http (`Server.Shutdown`), context, errors.
  <https://pkg.go.dev/net/http#Server.Shutdown>, <https://pkg.go.dev/context>, <https://pkg.go.dev/errors>
- Lab: `labs/22-coding/go/infra`.
