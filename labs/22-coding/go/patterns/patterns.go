// Package patterns: L11 data-structure and algorithm patterns in Go.
package patterns

import (
	"fmt"
	"slices"
	"sort"
)

// DeployOrder returns a start order where each service starts after its dependencies (Kahn's algorithm), ties
// alphabetical; an error names the services in a cycle. O(V+E).
func DeployOrder(deps map[string][]string) ([]string, error) {
	indeg := map[string]int{}
	users := map[string][]string{}
	for s, ds := range deps {
		if _, ok := indeg[s]; !ok {
			indeg[s] = 0
		}
		for _, d := range ds {
			if _, ok := indeg[d]; !ok {
				indeg[d] = 0
			}
			indeg[s]++
			users[d] = append(users[d], s)
		}
	}
	var q []string
	for n, k := range indeg {
		if k == 0 {
			q = append(q, n)
		}
	}
	sort.Strings(q)
	var out []string
	for len(q) > 0 {
		n := q[0]
		q = q[1:]
		out = append(out, n)
		us := users[n]
		sort.Strings(us)
		for _, u := range us {
			indeg[u]--
			if indeg[u] == 0 {
				q = append(q, u)
			}
		}
	}
	if len(out) != len(indeg) {
		var cyc []string
		for n, k := range indeg {
			if k > 0 {
				cyc = append(cyc, n)
			}
		}
		sort.Strings(cyc)
		return nil, fmt.Errorf("cycle among %v", cyc)
	}
	return out, nil
}

// MergeIntervals merges overlapping or touching [start, end] pairs. O(n log n).
func MergeIntervals(in [][2]int) [][2]int {
	s := slices.Clone(in)
	slices.SortFunc(s, func(a, b [2]int) int { return a[0] - b[0] })
	var out [][2]int
	for _, iv := range s {
		if n := len(out); n > 0 && iv[0] <= out[n-1][1] {
			out[n-1][1] = max(out[n-1][1], iv[1])
		} else {
			out = append(out, iv)
		}
	}
	return out
}

// MaxInWindow is the largest number of sorted timestamps within any window (two pointers, O(n)).
func MaxInWindow(ts []int64, window int64) int {
	best, lo := 0, 0
	for hi, t := range ts {
		for t-ts[lo] >= window {
			lo++
		}
		best = max(best, hi-lo+1)
	}
	return best
}
