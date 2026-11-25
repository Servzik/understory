// The G12 lab's service: a fixed pool of workers in front of a slow resource, so its capacity is known.
//
//	GET /work         wait for one of POOL workers, then hold it for a service time (exponential with mean MEAN_MS,
//	                  or constant with DIST=const); responds with the wait and service times in milliseconds
//	GET /stall?ms=N   for N milliseconds no worker starts new work (a lock, a GC pause, a failover); responds
//	                  with the service's clock when the stall began (Unix ms)
//	GET /cpu?n=N      CPU-bound work: N rounds of a hash loop, no pool (for the CPU-limit experiment)
//	GET /arrivals     arrival times of /work and /cpu requests (Unix milliseconds), oldest first, at most 200,000
//	GET /stats        requests, in-flight now, time-averaged in-flight and mean worker hold time since the last
//	                  /stats?reset=1,
//	                  GOMAXPROCS, POOL, MEAN_MS, and the container's cgroup cpu.stat; for G14 also requests waiting
//	                  for a worker, shed (503 because MAXQ were already waiting), cancelled (the caller went away
//	                  while waiting, with HONOR_CANCEL=1), completed, and wasted (completed after the caller left)
//
// G14 options: MAXQ=N refuses a request with 503 when N requests are already waiting (load shedding);
// HONOR_CANCEL=1 makes a waiting request give up when its caller disconnects.
//
// The pool models any bounded resource: database connections, worker threads, a licence.
package main

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"math/rand/v2"
	"net/http"
	"os"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var (
	pool             int
	meanMS           float64
	constant         bool
	sem              chan struct{}
	gate             sync.RWMutex // a stall takes the write lock; work takes the read lock before it starts
	requests         atomic.Int64
	inflight         atomic.Int64
	areaMu           sync.Mutex
	area             float64 // integral of in-flight over time, for the time average
	lastT, sinceT    time.Time
	lastN            int64
	arrMu            sync.Mutex
	arrivals         []int64
	holdMu           sync.Mutex
	holdSum          float64 // milliseconds a worker was held (from taking it to giving it back), summed
	holdN            int64
	maxq             int  // MAXQ: requests allowed to wait for a worker (0: unlimited)
	honor            bool // HONOR_CANCEL=1: stop waiting when the caller goes away
	waiting, shed    atomic.Int64
	cancelled        atomic.Int64
	completed        atomic.Int64
	wasted           atomic.Int64 // completed although the caller had already gone
)

func env(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

// account adds the in-flight area up to now, then changes in-flight by delta
func account(delta int64) {
	areaMu.Lock()
	now := time.Now()
	area += float64(lastN) * now.Sub(lastT).Seconds()
	lastT = now
	lastN += delta
	areaMu.Unlock()
	inflight.Add(delta)
}

func arrive(t time.Time) {
	arrMu.Lock()
	if len(arrivals) < 200000 {
		arrivals = append(arrivals, t.UnixMilli())
	}
	arrMu.Unlock()
}

func work(w http.ResponseWriter, r *http.Request) {
	t0 := time.Now()
	arrive(t0)
	account(1)
	defer account(-1)
	requests.Add(1)
	if q := waiting.Add(1); maxq > 0 && q > int64(maxq) { // load shedding: the queue is full, refuse at once
		waiting.Add(-1)
		shed.Add(1)
		w.WriteHeader(503)
		return
	}
	if honor { // cancellation-aware: a request whose caller has gone stops waiting
		select {
		case sem <- struct{}{}:
		case <-r.Context().Done():
			waiting.Add(-1)
			cancelled.Add(1)
			return
		}
	} else {
		sem <- struct{}{}
	}
	waiting.Add(-1)
	h0 := time.Now()
	gate.RLock()
	gate.RUnlock()
	wait := time.Since(t0)
	svc := meanMS
	if !constant {
		svc = rand.ExpFloat64() * meanMS
	}
	time.Sleep(time.Duration(svc * float64(time.Millisecond)))
	hold := time.Since(h0)
	<-sem
	holdMu.Lock()
	holdSum += hold.Seconds() * 1000
	holdN++
	holdMu.Unlock()
	completed.Add(1)
	if r.Context().Err() != nil { // the caller gave up while this request was being served: wasted work
		wasted.Add(1)
	}
	fmt.Fprintf(w, `{"wait_ms":%.3f,"svc_ms":%.3f}`, float64(wait.Microseconds())/1000, svc)
}

func stall(w http.ResponseWriter, r *http.Request) {
	ms, _ := strconv.Atoi(r.URL.Query().Get("ms"))
	locked := make(chan int64)
	go func() {
		gate.Lock()
		locked <- time.Now().UnixMilli()
		time.Sleep(time.Duration(ms) * time.Millisecond)
		gate.Unlock()
	}()
	fmt.Fprintf(w, "%d\n", <-locked) // the service's clock when the stall began (Unix ms)
}

func cpu(w http.ResponseWriter, r *http.Request) {
	arrive(time.Now())
	account(1)
	defer account(-1)
	requests.Add(1)
	n, _ := strconv.Atoi(r.URL.Query().Get("n"))
	t0 := time.Now()
	h := sha256.Sum256([]byte("g12"))
	for i := 0; i < n; i++ {
		h = sha256.Sum256(h[:])
	}
	fmt.Fprintf(w, `{"ms":%.3f,"h":"%x"}`, float64(time.Since(t0).Microseconds())/1000, h[:4])
}

func stats(w http.ResponseWriter, r *http.Request) {
	account(0)
	areaMu.Lock()
	el := time.Since(sinceT).Seconds()
	avg := 0.0
	if el > 0 {
		avg = area / el
	}
	if r.URL.Query().Get("reset") == "1" {
		area, sinceT = 0, time.Now()
	}
	areaMu.Unlock()
	holdMu.Lock()
	hold := 0.0
	if holdN > 0 {
		hold = holdSum / float64(holdN)
	}
	hn := holdN
	if r.URL.Query().Get("reset") == "1" {
		holdSum, holdN = 0, 0
	}
	holdMu.Unlock()
	cs := map[string]int64{}
	if b, err := os.ReadFile("/sys/fs/cgroup/cpu.stat"); err == nil {
		for _, l := range strings.Split(strings.TrimSpace(string(b)), "\n") {
			f := strings.Fields(l)
			if len(f) == 2 {
				v, _ := strconv.ParseInt(f[1], 10, 64)
				cs[f[0]] = v
			}
		}
	}
	cpuMax, _ := os.ReadFile("/sys/fs/cgroup/cpu.max")
	json.NewEncoder(w).Encode(map[string]any{
		"requests": requests.Load(), "inflight": inflight.Load(), "inflight_avg": avg, "avg_window_s": el,
		"gomaxprocs": runtime.GOMAXPROCS(0), "numcpu": runtime.NumCPU(), "pool": pool, "mean_ms": meanMS,
		"constant": constant, "cpu_stat": cs, "cpu_max": strings.TrimSpace(string(cpuMax)),
		"hold_ms_avg": hold, "hold_n": hn,
		"waiting": waiting.Load(), "shed": shed.Load(), "cancelled": cancelled.Load(), "completed": completed.Load(),
		"wasted": wasted.Load(), "maxq": maxq, "honor_cancel": honor,
	})
}

func main() {
	pool, _ = strconv.Atoi(env("POOL", "4"))
	meanMS, _ = strconv.ParseFloat(env("MEAN_MS", "10"), 64)
	constant = env("DIST", "exp") == "const"
	maxq, _ = strconv.Atoi(env("MAXQ", "0"))
	honor = env("HONOR_CANCEL", "0") == "1"
	sem = make(chan struct{}, pool)
	lastT, sinceT = time.Now(), time.Now()
	http.HandleFunc("/work", work)
	http.HandleFunc("/stall", stall)
	http.HandleFunc("/cpu", cpu)
	http.HandleFunc("/stats", stats)
	http.HandleFunc("/arrivals", func(w http.ResponseWriter, r *http.Request) {
		arrMu.Lock()
		defer arrMu.Unlock()
		if r.URL.Query().Get("reset") == "1" {
			arrivals = arrivals[:0]
			return
		}
		json.NewEncoder(w).Encode(arrivals)
	})
	http.ListenAndServe(":8080", nil)
}
