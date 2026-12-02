// Package limits: L7 token bucket, sliding-window log and LRU cache in Go. Safe for concurrent use; the clock is
// injected so tests are deterministic.
package limits

import (
	"container/list"
	"sync"
	"time"
)

// Clock returns the current time.
type Clock func() time.Time

// TokenBucket admits rate events a second with bursts up to burst.
type TokenBucket struct {
	mu          sync.Mutex
	rate, burst float64
	tokens      float64
	last        time.Time
	now         Clock
}

// NewTokenBucket starts full.
func NewTokenBucket(rate, burst float64, now Clock) *TokenBucket {
	return &TokenBucket{rate: rate, burst: burst, tokens: burst, last: now(), now: now}
}

// Allow spends one token if available.
func (b *TokenBucket) Allow() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	t := b.now()
	b.tokens = min(b.burst, b.tokens+t.Sub(b.last).Seconds()*b.rate)
	b.last = t
	if b.tokens >= 1 {
		b.tokens--
		return true
	}
	return false
}

// SlidingWindow admits at most limit events in any window.
type SlidingWindow struct {
	mu     sync.Mutex
	limit  int
	window time.Duration
	log    []time.Time
	now    Clock
}

// NewSlidingWindow creates an empty log.
func NewSlidingWindow(limit int, window time.Duration, now Clock) *SlidingWindow {
	return &SlidingWindow{limit: limit, window: window, now: now}
}

// Allow records the event if fewer than limit happened in the last window.
func (w *SlidingWindow) Allow() bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	t := w.now()
	i := 0
	for i < len(w.log) && !w.log[i].After(t.Add(-w.window)) {
		i++
	}
	w.log = w.log[i:]
	if len(w.log) < w.limit {
		w.log = append(w.log, t)
		return true
	}
	return false
}

// LRU is a least-recently-used cache: a map to list elements; front is most recent. O(1) Get and Put.
type LRU struct {
	mu  sync.Mutex
	cap int
	ll  *list.List
	m   map[string]*list.Element
}

type entry struct {
	k string
	v any
}

// NewLRU panics for capacity <= 0 (a programming error).
func NewLRU(capacity int) *LRU {
	if capacity <= 0 {
		panic("capacity must be positive")
	}
	return &LRU{cap: capacity, ll: list.New(), m: map[string]*list.Element{}}
}

// Get returns the value and marks it recently used.
func (c *LRU) Get(k string) (any, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if e, ok := c.m[k]; ok {
		c.ll.MoveToFront(e)
		return e.Value.(*entry).v, true
	}
	return nil, false
}

// Put inserts or updates, evicting the least recently used when full.
func (c *LRU) Put(k string, v any) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if e, ok := c.m[k]; ok {
		e.Value.(*entry).v = v
		c.ll.MoveToFront(e)
		return
	}
	c.m[k] = c.ll.PushFront(&entry{k, v})
	if c.ll.Len() > c.cap {
		old := c.ll.Back()
		c.ll.Remove(old)
		delete(c.m, old.Value.(*entry).k)
	}
}
