package retry

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"time"
)

func TestDoRetriesThenSucceeds(t *testing.T) {
	var sleeps []time.Duration
	sl := func(_ context.Context, d time.Duration) error { sleeps = append(sleeps, d); return nil }
	n := 0
	err := Do(context.Background(), 5, 100*time.Millisecond, time.Second, sl, func() float64 { return 1 }, func() error {
		n++
		if n < 3 {
			return fmt.Errorf("503: %w", ErrRetryable)
		}
		return nil
	})
	if err != nil || n != 3 || len(sleeps) != 2 || sleeps[1] != 200*time.Millisecond {
		t.Fatalf("err=%v n=%d sleeps=%v", err, n, sleeps)
	}
}

func TestDoStopsOnPermanentError(t *testing.T) {
	n := 0
	perm := errors.New("400")
	err := Do(context.Background(), 5, time.Millisecond, time.Second, RealSleep, Jitter, func() error { n++; return perm })
	if !errors.Is(err, perm) || n != 1 {
		t.Fatalf("err=%v n=%d", err, n)
	}
}

func TestDoHonoursContext(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	start := time.Now()
	err := Do(ctx, 10, time.Second, 10*time.Second, RealSleep, func() float64 { return 1 }, func() error { return ErrRetryable })
	if !errors.Is(err, context.DeadlineExceeded) || time.Since(start) > 900*time.Millisecond {
		t.Fatalf("err=%v after %v", err, time.Since(start))
	}
}

func TestCap(t *testing.T) {
	var max time.Duration
	sl := func(_ context.Context, d time.Duration) error {
		if d > max {
			max = d
		}
		return nil
	}
	_ = Do(context.Background(), 10, time.Second, 5*time.Second, sl, func() float64 { return 1 }, func() error { return ErrRetryable })
	if max != 5*time.Second {
		t.Fatalf("cap: %v", max)
	}
}

func TestHealth(t *testing.T) {
	h := &Health{Rise: 2, Fall: 3, Up: true}
	in := []bool{false, false, true, false, false, false, true, true}
	want := []bool{true, true, true, true, true, false, false, true}
	for i, x := range in {
		if got := h.Observe(x); got != want[i] {
			t.Fatalf("step %d: got %v", i, got)
		}
	}
}
