// Package retry: L8 retries with exponential backoff and full jitter, honouring a context, and a health state with
// rise/fall hysteresis.
package retry

import (
	"context"
	"errors"
	"math/rand/v2"
	"time"
)

// ErrRetryable marks failures worth retrying; wrap it (fmt.Errorf("...: %w", ErrRetryable)).
var ErrRetryable = errors.New("retryable")

// Sleeper waits d or returns early with ctx.Err() when the context ends.
type Sleeper func(ctx context.Context, d time.Duration) error

// RealSleep sleeps with cancellation.
func RealSleep(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-t.C:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// Do calls fn up to attempts times while it returns an error wrapping ErrRetryable, sleeping a random duration in
// [0, min(cap, base*2^n)) between tries (full jitter). It stops at once when ctx ends.
func Do(ctx context.Context, attempts int, base, cap time.Duration, sleep Sleeper, jitter func() float64, fn func() error) error {
	var err error
	for n := 0; n < attempts; n++ {
		if err = fn(); err == nil || !errors.Is(err, ErrRetryable) {
			return err
		}
		if n == attempts-1 {
			break
		}
		d := min(cap, base<<n)
		if serr := sleep(ctx, time.Duration(jitter()*float64(d))); serr != nil {
			return errors.Join(err, serr)
		}
	}
	return err
}

// Jitter is the default source of randomness for Do.
func Jitter() float64 { return rand.Float64() }

// Health goes down after fall consecutive failures and up after rise consecutive successes.
type Health struct {
	Rise, Fall int
	Up         bool
	streak     int
}

// Observe records one check result and returns the state.
func (h *Health) Observe(ok bool) bool {
	if ok == h.Up {
		h.streak = 0
		return h.Up
	}
	h.streak++
	need := h.Fall
	if ok {
		need = h.Rise
	}
	if h.streak >= need {
		h.Up, h.streak = ok, 0
	}
	return h.Up
}
