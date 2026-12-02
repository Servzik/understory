package api

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strconv"
	"sync/atomic"
	"testing"
	"time"
)

func TestAll(t *testing.T) {
	data := []int{0, 1, 2, 3, 4, 5, 6}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start, _ := strconv.Atoi(r.URL.Query().Get("cursor"))
		n, _ := strconv.Atoi(r.URL.Query().Get("limit"))
		end := min(start+n, len(data))
		p := map[string]any{"items": data[start:end], "next": ""}
		if end < len(data) {
			p["next"] = strconv.Itoa(end)
		}
		json.NewEncoder(w).Encode(p)
	}))
	defer srv.Close()
	items, err := All(context.Background(), srv.Client(), srv.URL, 3)
	if err != nil || len(items) != 7 || string(items[6]) != "6" {
		t.Fatalf("%v %v", items, err)
	}
}

func TestRetry429(t *testing.T) {
	var n atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if n.Add(1) < 3 {
			w.Header().Set("Retry-After", "2")
			w.WriteHeader(429)
			return
		}
		w.Write([]byte(`{"ok":true}`))
	}))
	defer srv.Close()
	var waits []time.Duration
	var v map[string]bool
	err := GetWithRetry(context.Background(), srv.Client(), srv.URL, &v, 4, func(d time.Duration) { waits = append(waits, d) })
	if err != nil || !v["ok"] || len(waits) != 2 || waits[0] != 2*time.Second {
		t.Fatalf("err=%v v=%v waits=%v", err, v, waits)
	}
}

func TestNoRetryOn404(t *testing.T) {
	var n atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { n.Add(1); w.WriteHeader(404) }))
	defer srv.Close()
	err := GetWithRetry(context.Background(), srv.Client(), srv.URL, &struct{}{}, 4, func(time.Duration) {})
	if se, ok := err.(*StatusError); !ok || se.Code != 404 || n.Load() != 1 {
		t.Fatalf("err=%v calls=%d", err, n.Load())
	}
}
