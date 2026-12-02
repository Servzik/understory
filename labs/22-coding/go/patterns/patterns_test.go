package patterns

import (
	"slices"
	"strings"
	"testing"
)

func TestDeployOrder(t *testing.T) {
	got, err := DeployOrder(map[string][]string{"api": {"db", "cache"}, "web": {"api"}, "cache": nil, "db": nil})
	if err != nil || !slices.Equal(got, []string{"cache", "db", "api", "web"}) {
		t.Fatalf("%v %v", got, err)
	}
	_, err = DeployOrder(map[string][]string{"a": {"b"}, "b": {"c"}, "c": {"a"}, "d": nil})
	if err == nil || !strings.Contains(err.Error(), "[a b c]") {
		t.Fatalf("cycle: %v", err)
	}
}

func TestMergeIntervals(t *testing.T) {
	got := MergeIntervals([][2]int{{5, 8}, {1, 3}, {2, 4}, {8, 9}, {11, 12}})
	if !slices.Equal(got, [][2]int{{1, 4}, {5, 9}, {11, 12}}) {
		t.Fatalf("%v", got)
	}
}

func TestMaxInWindow(t *testing.T) {
	if got := MaxInWindow([]int64{0, 1, 2, 10, 11, 12, 13}, 5); got != 4 {
		t.Fatalf("%d", got)
	}
	if MaxInWindow(nil, 5) != 0 {
		t.Fatal("empty")
	}
}
