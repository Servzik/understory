// A small, controllable exporter for the G3 and G4 labs.
//
//	/metrics                 Prometheus exposition (text, OpenMetrics or protobuf, negotiated)
//	/set?n=N&gen=G           expose N series demo_series{id="gG-i"}; a new gen means new label values (churn)
//	/flag?on=0|1             expose demo_flag (normal) and demo_ts_gauge (explicit timestamp) or not
//	/observe?n=N&seed=S      observe N latencies (75% 20-200 ms, 5% 260-290 ms, 20% 300-450 ms)
//	/truth                   exact share under 300 ms and exact quantiles of everything observed
package main

import (
	"fmt"
	"math/rand"
	"net/http"
	"sort"
	"strconv"
	"sync"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

type state struct {
	mu      sync.Mutex
	n, gen  int
	flag    bool
	flagTS  time.Time
	values  []float64
	hist    prometheus.Histogram
	seriesD *prometheus.Desc
	flagD   *prometheus.Desc
	tsD     *prometheus.Desc
}

func (s *state) Describe(ch chan<- *prometheus.Desc) {
	ch <- s.seriesD
	ch <- s.flagD
	ch <- s.tsD
}

func (s *state) Collect(ch chan<- prometheus.Metric) {
	s.mu.Lock()
	n, gen, flag, ts := s.n, s.gen, s.flag, s.flagTS
	s.mu.Unlock()
	for i := 0; i < n; i++ {
		ch <- prometheus.MustNewConstMetric(s.seriesD, prometheus.GaugeValue, float64(i%100), fmt.Sprintf("g%d-%d", gen, i))
	}
	if flag {
		ch <- prometheus.MustNewConstMetric(s.flagD, prometheus.GaugeValue, 1)
		ch <- prometheus.NewMetricWithTimestamp(ts, prometheus.MustNewConstMetric(s.tsD, prometheus.GaugeValue, 1))
	}
}

func sample(r *rand.Rand) float64 {
	u := r.Float64()
	switch {
	case u < 0.75:
		return 0.02 + r.Float64()*0.18
	case u < 0.80:
		return 0.26 + r.Float64()*0.03
	default:
		return 0.30 + r.Float64()*0.15
	}
}

func main() {
	s := &state{
		seriesD: prometheus.NewDesc("demo_series", "One series per id label value.", []string{"id"}, nil),
		flagD:   prometheus.NewDesc("demo_flag", "Present while the flag is on.", nil, nil),
		tsD:     prometheus.NewDesc("demo_ts_gauge", "Present while the flag is on, exposed with an explicit timestamp.", nil, nil),
	}
	s.hist = prometheus.NewHistogram(prometheus.HistogramOpts{
		Name:                        "demo_latency_seconds",
		Help:                        "Synthetic latencies with classic and native buckets.",
		Buckets:                     []float64{0.1, 0.25, 0.5, 1},
		NativeHistogramBucketFactor: 1.1,
	})
	reg := prometheus.NewRegistry()
	reg.MustRegister(s, s.hist)

	http.Handle("/metrics", promhttp.HandlerFor(reg, promhttp.HandlerOpts{EnableOpenMetrics: true}))
	http.HandleFunc("/set", func(w http.ResponseWriter, r *http.Request) {
		n, _ := strconv.Atoi(r.URL.Query().Get("n"))
		g, _ := strconv.Atoi(r.URL.Query().Get("gen"))
		s.mu.Lock()
		s.n, s.gen = n, g
		s.mu.Unlock()
		fmt.Fprintf(w, "n=%d gen=%d\n", n, g)
	})
	http.HandleFunc("/flag", func(w http.ResponseWriter, r *http.Request) {
		on := r.URL.Query().Get("on") == "1"
		s.mu.Lock()
		s.flag = on
		if on {
			s.flagTS = time.Now()
		}
		s.mu.Unlock()
		fmt.Fprintf(w, "flag=%v ts=%d\n", on, s.flagTS.UnixMilli())
	})
	http.HandleFunc("/observe", func(w http.ResponseWriter, r *http.Request) {
		n, _ := strconv.Atoi(r.URL.Query().Get("n"))
		seed, _ := strconv.ParseInt(r.URL.Query().Get("seed"), 10, 64)
		rng := rand.New(rand.NewSource(seed))
		s.mu.Lock()
		for i := 0; i < n; i++ {
			v := sample(rng)
			s.values = append(s.values, v)
			s.hist.Observe(v)
		}
		total := len(s.values)
		s.mu.Unlock()
		fmt.Fprintf(w, "observed=%d total=%d\n", n, total)
	})
	http.HandleFunc("/truth", func(w http.ResponseWriter, r *http.Request) {
		s.mu.Lock()
		v := append([]float64(nil), s.values...)
		s.mu.Unlock()
		sort.Float64s(v)
		if len(v) == 0 {
			fmt.Fprintln(w, "no values")
			return
		}
		under := sort.SearchFloat64s(v, 0.3)
		q := func(p float64) float64 { return v[int(p*float64(len(v)-1))] }
		fmt.Fprintf(w, "count=%d under_0.3=%.4f q0.5=%.4f q0.8=%.4f q0.9=%.4f q0.99=%.4f\n",
			len(v), float64(under)/float64(len(v)), q(0.5), q(0.8), q(0.9), q(0.99))
	})
	if err := http.ListenAndServe(":8080", nil); err != nil {
		panic(err)
	}
}
