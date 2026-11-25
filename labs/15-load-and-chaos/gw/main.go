// The G14 lab's gateway: one user request becomes one or more attempts against the backend (svc/), under a policy
// set by environment variables:
//
//	BACKEND      backend URL (http://g14-svc:8080/work)
//	DEADLINE_MS  the user request's total time budget (1000); the gateway answers 504 when it runs out
//	TIMEOUT_MS   per-attempt timeout (100)
//	RETRIES      extra attempts after the first (0)
//	BACKOFF      none | exp: before retry n wait BASE_MS x 2^(n-1) (BASE_MS 25), capped at 1 s
//	JITTER       none | full: wait a uniform random time between 0 and the backoff
//	BUDGET       0 (off) or the ratio of retries to requests allowed (0.1): each request adds BUDGET tokens, each
//	             retry spends one, at most 10 tokens are kept (Finagle-like, without Finagle's time-to-live on
//	             deposits or its minimum retries per second; gRPC's throttling works on failures and successes instead)
//	BREAKER      off | on: over a sliding 1 s window, at least 20 attempts with 50% or more failing opens the
//	             breaker for 2 s; then 5 probe attempts are let through (half-open), and all 5 succeeding closes it
//
//	GET /api     a user request: 200 if an attempt succeeded within the deadline, 503 if none did, 504 at the deadline
//	GET /series  per-second counters since the last /reset: user requests, successes, backend attempts, retries,
//	             breaker rejections, budget denials
//	GET /stats   totals, the breaker's state and how often it opened; GET /reset clears them and returns the reset
//	             time (Unix ms)
package main

import (
	"context"
	"encoding/json"
	"math/rand/v2"
	"net/http"
	"os"
	"strconv"
	"sync"
	"time"
)

func env(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}
func envf(k, d string) float64 { v, _ := strconv.ParseFloat(env(k, d), 64); return v }

var (
	backend                       = env("BACKEND", "http://g14-svc:8080/work")
	deadline                      = time.Duration(envf("DEADLINE_MS", "1000")) * time.Millisecond
	timeout                       = time.Duration(envf("TIMEOUT_MS", "100")) * time.Millisecond
	retries                       = int(envf("RETRIES", "0"))
	backoff                       = env("BACKOFF", "none")
	base                          = time.Duration(envf("BASE_MS", "25")) * time.Millisecond
	jitter                        = env("JITTER", "none")
	budgetRatio                   = envf("BUDGET", "0")
	breakerOn                     = env("BREAKER", "off") == "on"
	client                        = &http.Client{Transport: &http.Transport{MaxIdleConnsPerHost: 2000, MaxIdleConns: 2000}}
	mu                            sync.Mutex
	t0                            = time.Now()
	series                        = map[int]*[6]int64{} // second -> requests, ok, attempts, retries, breaker rejects, budget denials
	tokens                        = 0.0
	bwin                          [10][2]int64 // breaker window: 10 buckets of 100 ms, {attempts, failures}
	bslot                         int64
	bstate                        = "closed" // closed | open | half
	bopenUntil                    time.Time
	bprobes, bprobeOK, bopenCount int
)

func count(i int) {
	mu.Lock()
	s := int(time.Since(t0).Seconds())
	if series[s] == nil {
		series[s] = &[6]int64{}
	}
	series[s][i]++
	mu.Unlock()
}

// breaker: allow reports whether an attempt may go out; record reports its result
func allow() bool {
	mu.Lock()
	defer mu.Unlock()
	now := time.Now()
	switch bstate {
	case "open":
		if now.Before(bopenUntil) {
			return false
		}
		bstate, bprobes, bprobeOK = "half", 0, 0
		fallthrough
	case "half":
		if bprobes >= 5 {
			return false
		}
		bprobes++
	}
	return true
}

func record(ok bool) {
	mu.Lock()
	defer mu.Unlock()
	now := time.Now()
	slot := now.UnixMilli() / 100
	if slot != bslot {
		for s := bslot + 1; s <= slot && s <= bslot+10; s++ {
			bwin[s%10] = [2]int64{}
		}
		bslot = slot
	}
	bwin[slot%10][0]++
	if !ok {
		bwin[slot%10][1]++
	}
	switch bstate {
	case "half":
		if !ok {
			bstate, bopenUntil = "open", now.Add(2*time.Second)
			bopenCount++
		} else if bprobeOK++; bprobeOK >= 5 {
			bstate = "closed"
			bwin = [10][2]int64{}
		}
	case "closed":
		var n, f int64
		for _, b := range bwin {
			n += b[0]
			f += b[1]
		}
		if n >= 20 && f*2 >= n {
			bstate, bopenUntil = "open", now.Add(2*time.Second)
			bopenCount++
		}
	}
}

func attempt(ctx context.Context) bool {
	actx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	req, _ := http.NewRequestWithContext(actx, "GET", backend, nil)
	resp, err := client.Do(req)
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	buf := make([]byte, 256)
	for {
		if _, e := resp.Body.Read(buf); e != nil {
			break
		}
	}
	return resp.StatusCode == 200
}

func api(w http.ResponseWriter, r *http.Request) {
	count(0)
	ctx, cancel := context.WithTimeout(r.Context(), deadline)
	defer cancel()
	mu.Lock()
	tokens += budgetRatio
	if tokens > 10 {
		tokens = 10
	}
	mu.Unlock()
	for n := 0; n <= retries; n++ {
		if n > 0 {
			if budgetRatio > 0 {
				mu.Lock()
				okb := tokens >= 1
				if okb {
					tokens--
				}
				mu.Unlock()
				if !okb {
					count(5)
					break
				}
			}
			if backoff == "exp" {
				b := base << (n - 1)
				if b > time.Second {
					b = time.Second
				}
				if jitter == "full" {
					b = time.Duration(rand.Int64N(int64(b) + 1))
				}
				select {
				case <-time.After(b):
				case <-ctx.Done():
				}
			}
			if ctx.Err() != nil {
				break
			}
		}
		if breakerOn && !allow() {
			count(4)
			if n > 0 && budgetRatio > 0 { // the retry never went out: give its token back
				mu.Lock()
				tokens++
				mu.Unlock()
			}
			break
		}
		if n > 0 {
			count(3)
		}
		count(2)
		ok := attempt(ctx)
		if breakerOn {
			record(ok)
		}
		if ok {
			count(1)
			w.WriteHeader(200)
			return
		}
		if ctx.Err() != nil {
			break
		}
	}
	if ctx.Err() != nil {
		w.WriteHeader(504)
		return
	}
	w.WriteHeader(503)
}

func main() {
	http.HandleFunc("/api", api)
	http.HandleFunc("/series", func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		out := map[string][6]int64{}
		for s, v := range series {
			out[strconv.Itoa(s)] = *v
		}
		json.NewEncoder(w).Encode(out)
	})
	http.HandleFunc("/stats", func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		var tot [6]int64
		for _, v := range series {
			for i := range tot {
				tot[i] += v[i]
			}
		}
		json.NewEncoder(w).Encode(map[string]any{"totals": tot, "breaker": bstate, "breaker_opened": bopenCount,
			"policy": map[string]any{"timeout_ms": timeout.Milliseconds(), "retries": retries, "backoff": backoff,
				"jitter": jitter, "budget": budgetRatio, "breaker": breakerOn, "deadline_ms": deadline.Milliseconds()}})
	})
	http.HandleFunc("/reset", func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		series, t0 = map[int]*[6]int64{}, time.Now()
		bopenCount = 0
		mu.Unlock()
		w.Write([]byte(strconv.FormatInt(t0.UnixMilli(), 10))) // the reset time, so callers can align windows
	})
	http.ListenAndServe(":8080", nil)
}
