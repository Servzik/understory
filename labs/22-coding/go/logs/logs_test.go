package logs

import (
	"bufio"
	"errors"
	"strings"
	"testing"
)

const sample = `10.0.0.1 - - [02/Dec/2026:10:00:01 +0000] "GET /a HTTP/1.1" 200 12 "-" "curl" 0.010
10.0.0.2 - - [02/Dec/2026:10:00:30 +0000] "GET /b HTTP/1.1" 500 0 "-" "curl" 0.200
10.0.0.1 - - [02/Dec/2026:10:01:05 +0000] "POST /a HTTP/1.1" 502 0 "-" "curl" 1.500
garbage line
10.0.0.3 - - [02/Dec/2026:10:01:59 +0000] "GET /a HTTP/1.1" 200 12 "-" "curl" 0.020`

func TestSummarize(t *testing.T) {
	s := Summarize(strings.NewReader(sample))
	if s.Status[200] != 2 || s.Status[500] != 1 || s.Status[502] != 1 {
		t.Fatalf("status %v", s.Status)
	}
	if s.Paths["/a"] != 3 || s.Malformed != 1 || s.P95 != 1.5 {
		t.Fatalf("paths %v malformed %d p95 %v", s.Paths, s.Malformed, s.P95)
	}
}

func TestSummarizeEmpty(t *testing.T) {
	if s := Summarize(strings.NewReader("")); s.P95 != 0 || s.Malformed != 0 {
		t.Fatalf("%+v", s)
	}
}

func TestTooLongLineIsReported(t *testing.T) {
	long := strings.Repeat("x", 2*1024*1024) // over the 1 MiB maximum set in Summarize
	s := Summarize(strings.NewReader(sample + "\n" + long + "\n" + sample))
	if !errors.Is(s.Err, bufio.ErrTooLong) {
		t.Fatalf("want bufio.ErrTooLong, got %v", s.Err)
	}
	if s.Status[200] != 2 {
		t.Fatalf("lines before the long one should be counted, after it not: %v", s.Status)
	}
}

func TestMergeSorted(t *testing.T) {
	a := []Item{{Key: 1, Value: "a1"}, {Key: 4, Value: "a4"}}
	b := []Item{{Key: 2, Value: "b2"}, {Key: 3, Value: "b3"}, {Key: 9, Value: "b9"}}
	got := MergeSorted([][]Item{a, b, nil})
	want := []string{"a1", "b2", "b3", "a4", "b9"}
	for i, w := range want {
		if got[i].Value != w {
			t.Fatalf("got %v", got)
		}
	}
}
