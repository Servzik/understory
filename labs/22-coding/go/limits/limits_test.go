package limits

import (
	"sync"
	"testing"
	"time"
)

type fake struct{ t time.Time }

func (f *fake) now() time.Time { return f.t }

func TestTokenBucket(t *testing.T) {
	f := &fake{time.Unix(0, 0)}
	b := NewTokenBucket(2, 3, f.now)
	got := []bool{b.Allow(), b.Allow(), b.Allow(), b.Allow()}
	if got[0] != true || got[2] != true || got[3] != false {
		t.Fatalf("%v", got)
	}
	f.t = f.t.Add(500 * time.Millisecond)
	if !b.Allow() || b.Allow() {
		t.Fatal("refill after 0.5 s should allow exactly one")
	}
	f.t = f.t.Add(100 * time.Second)
	n := 0
	for i := 0; i < 10; i++ {
		if b.Allow() {
			n++
		}
	}
	if n != 3 {
		t.Fatalf("burst cap: %d", n)
	}
}

func TestSlidingWindow(t *testing.T) {
	f := &fake{time.Unix(0, 0)}
	w := NewSlidingWindow(2, 10*time.Second, f.now)
	if !w.Allow() || !w.Allow() || w.Allow() {
		t.Fatal("limit 2")
	}
	f.t = time.Unix(0, 0).Add(9900 * time.Millisecond)
	if w.Allow() {
		t.Fatal("still inside the window")
	}
	f.t = time.Unix(10, 0)
	if !w.Allow() {
		t.Fatal("window passed")
	}
}

func TestLRU(t *testing.T) {
	c := NewLRU(2)
	c.Put("a", 1)
	c.Put("b", 2)
	c.Get("a")
	c.Put("c", 3)
	if _, ok := c.Get("b"); ok {
		t.Fatal("b should be evicted")
	}
	if v, _ := c.Get("a"); v != 1 {
		t.Fatal("a kept")
	}
}

func TestLRUConcurrent(t *testing.T) {
	c := NewLRU(100)
	var wg sync.WaitGroup
	for g := 0; g < 8; g++ {
		wg.Add(1)
		go func(g int) {
			defer wg.Done()
			for i := 0; i < 1000; i++ {
				c.Put(string(rune('a'+g)), i)
				c.Get(string(rune('a' + (i % 8))))
			}
		}(g)
	}
	wg.Wait()
	if c.ll.Len() != len(c.m) || c.ll.Len() > 100 {
		t.Fatal("list and map out of step")
	}
}
