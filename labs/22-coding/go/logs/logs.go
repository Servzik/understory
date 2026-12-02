// Package logs: L5 log parsing in Go (standard library only).
package logs

import (
	"bufio"
	"container/heap"
	"io"
	"regexp"
	"sort"
	"strconv"
	"time"
)

var line = regexp.MustCompile(`^(\S+) \S+ \S+ \[([^\]]+)\] "(\S+) (\S+) [^"]*" (\d{3}) (\d+|-) "[^"]*" "[^"]*" ([\d.]+)$`)

// Entry is one parsed access-log line.
type Entry struct {
	IP, Method, Path string
	Status           int
	Time             time.Time
	RT               float64
}

// Parse parses one combined-format line with a trailing request time; ok is false for malformed lines.
func Parse(s string) (Entry, bool) {
	m := line.FindStringSubmatch(s)
	if m == nil {
		return Entry{}, false
	}
	t, err := time.Parse("02/Jan/2006:15:04:05 -0700", m[2])
	if err != nil {
		return Entry{}, false
	}
	st, _ := strconv.Atoi(m[5])
	rt, _ := strconv.ParseFloat(m[7], 64)
	return Entry{IP: m[1], Method: m[3], Path: m[4], Status: st, Time: t, RT: rt}, true
}

// Summary holds status counts, path counts, the p95 request time (nearest rank) and malformed lines.
type Summary struct {
	Status    map[int]int
	Paths     map[string]int
	P95       float64
	Malformed int
	Err       error // the scanner's error, e.g. bufio.ErrTooLong for a line over the buffer: check it
}

// Summarize reads lines from r in one pass with a bufio.Scanner (constant memory per line).
func Summarize(r io.Reader) Summary {
	s := Summary{Status: map[int]int{}, Paths: map[string]int{}}
	var rts []float64
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 64*1024), 1024*1024) // long lines: raise the default 64 KiB limit
	for sc.Scan() {
		e, ok := Parse(sc.Text())
		if !ok {
			s.Malformed++
			continue
		}
		s.Status[e.Status]++
		s.Paths[e.Path]++
		rts = append(rts, e.RT)
	}
	s.Err = sc.Err() // without this check a too-long line ends the loop silently
	if len(rts) > 0 {
		sort.Float64s(rts)
		k := (95*len(rts) + 99) / 100 // ceil(0.95 n)
		s.P95 = rts[k-1]
	}
	return s
}

// Item is one line from one of k sorted sources.
type Item struct {
	Key    int64
	Value  string
	source int
}

type itemHeap []Item

func (h itemHeap) Len() int           { return len(h) }
func (h itemHeap) Less(i, j int) bool { return h[i].Key < h[j].Key }
func (h itemHeap) Swap(i, j int)      { h[i], h[j] = h[j], h[i] }
func (h *itemHeap) Push(x any)        { *h = append(*h, x.(Item)) }
func (h *itemHeap) Pop() any          { o := *h; n := len(o); x := o[n-1]; *h = o[:n-1]; return x }

// MergeSorted merges k sorted slices with a min-heap: O(n log k).
func MergeSorted(sources [][]Item) []Item {
	h := &itemHeap{}
	pos := make([]int, len(sources))
	for i, s := range sources {
		if len(s) > 0 {
			it := s[0]
			it.source = i
			heap.Push(h, it)
			pos[i] = 1
		}
	}
	var out []Item
	for h.Len() > 0 {
		it := heap.Pop(h).(Item)
		out = append(out, Item{Key: it.Key, Value: it.Value})
		if p := pos[it.source]; p < len(sources[it.source]) {
			nx := sources[it.source][p]
			nx.source = it.source
			heap.Push(h, nx)
			pos[it.source]++
		}
	}
	return out
}
