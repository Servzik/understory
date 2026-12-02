// Package conc: L6 concurrency patterns in Go: a bounded worker pool, fan-out/fan-in with the first result winning,
// and cancellation through context.
package conc

import (
	"context"
	"errors"
	"sync"
)

// Map applies fn to every input with at most workers goroutines; results keep input order. The first error cancels
// the remaining work through ctx and is returned.
func Map[T, R any](ctx context.Context, in []T, workers int, fn func(context.Context, T) (R, error)) ([]R, error) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	out := make([]R, len(in))
	jobs := make(chan int)
	var (
		wg       sync.WaitGroup
		once     sync.Once
		firstErr error
	)
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := range jobs {
				r, err := fn(ctx, in[i])
				if err != nil {
					once.Do(func() { firstErr = err; cancel() })
					continue
				}
				out[i] = r
			}
		}()
	}
feed:
	for i := range in {
		select {
		case jobs <- i:
		case <-ctx.Done():
			break feed
		}
	}
	close(jobs)
	wg.Wait()
	if firstErr != nil {
		return nil, firstErr
	}
	return out, ctx.Err()
}

// First runs every fn concurrently and returns the first success; the others are cancelled through ctx. It returns
// ctx.Err() if the deadline passes first, or all errors joined if every fn fails.
func First[R any](ctx context.Context, fns ...func(context.Context) (R, error)) (R, error) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	type res struct {
		r   R
		err error
	}
	ch := make(chan res, len(fns)) // buffered: losers never block after we return
	for _, f := range fns {
		go func() { r, err := f(ctx); ch <- res{r, err} }()
	}
	var errs []error
	for range fns {
		select {
		case x := <-ch:
			if x.err == nil {
				return x.r, nil
			}
			errs = append(errs, x.err)
		case <-ctx.Done():
			var zero R
			return zero, ctx.Err()
		}
	}
	var zero R
	return zero, errors.Join(errs...)
}
