package conc

import (
	"context"
	"errors"
	"sync/atomic"
	"testing"
	"time"
)

func TestMapBoundedAndOrdered(t *testing.T) {
	var live, peak atomic.Int32
	in := []int{1, 2, 3, 4, 5, 6, 7, 8, 9, 10}
	out, err := Map(context.Background(), in, 3, func(_ context.Context, x int) (int, error) {
		n := live.Add(1)
		for {
			p := peak.Load()
			if n <= p || peak.CompareAndSwap(p, n) {
				break
			}
		}
		time.Sleep(20 * time.Millisecond)
		live.Add(-1)
		return x * x, nil
	})
	if err != nil || out[9] != 100 || peak.Load() > 3 {
		t.Fatalf("out=%v err=%v peak=%d", out, err, peak.Load())
	}
}

func TestMapFirstErrorCancels(t *testing.T) {
	var started atomic.Int32
	boom := errors.New("boom")
	_, err := Map(context.Background(), make([]int, 100), 2, func(ctx context.Context, _ int) (int, error) {
		if started.Add(1) == 1 {
			return 0, boom
		}
		select {
		case <-ctx.Done():
			return 0, ctx.Err()
		case <-time.After(10 * time.Millisecond):
			return 0, nil
		}
	})
	if !errors.Is(err, boom) || started.Load() > 10 {
		t.Fatalf("err=%v started=%d (should stop early)", err, started.Load())
	}
}

func TestFirst(t *testing.T) {
	slow := func(ctx context.Context) (string, error) {
		select {
		case <-time.After(time.Second):
			return "slow", nil
		case <-ctx.Done():
			return "", ctx.Err()
		}
	}
	fast := func(context.Context) (string, error) { return "fast", nil }
	if r, err := First(context.Background(), slow, fast); r != "fast" || err != nil {
		t.Fatalf("%q %v", r, err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Millisecond)
	defer cancel()
	if _, err := First(ctx, slow); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("want deadline, got %v", err)
	}
}
