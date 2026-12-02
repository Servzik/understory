// Package api: L10 working with HTTP APIs in Go: cursor pagination and retrying 429/503 with Retry-After.
package api

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"strconv"
	"time"
)

// Page is one page of a cursor-paginated list.
type Page struct {
	Items []json.RawMessage `json:"items"`
	Next  string            `json:"next"`
}

// All follows cursors until Next is empty and returns every item.
func All(ctx context.Context, c *http.Client, base string, limit int) ([]json.RawMessage, error) {
	var out []json.RawMessage
	cursor := ""
	for {
		q := url.Values{"limit": {strconv.Itoa(limit)}}
		if cursor != "" {
			q.Set("cursor", cursor)
		}
		var p Page
		if err := getJSON(ctx, c, base+"?"+q.Encode(), &p); err != nil {
			return nil, err
		}
		out = append(out, p.Items...)
		if p.Next == "" {
			return out, nil
		}
		cursor = p.Next
	}
}

// StatusError is returned for non-2xx responses.
type StatusError struct {
	Code       int
	RetryAfter time.Duration
}

func (e *StatusError) Error() string { return fmt.Sprintf("status %d", e.Code) }

func getJSON(ctx context.Context, c *http.Client, u string, v any) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return err
	}
	resp, err := c.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		se := &StatusError{Code: resp.StatusCode}
		if s, err := strconv.Atoi(resp.Header.Get("Retry-After")); err == nil {
			se.RetryAfter = time.Duration(s) * time.Second
		}
		return se
	}
	return json.NewDecoder(resp.Body).Decode(v)
}

// GetWithRetry retries 429 and 503, waiting Retry-After when given, else backoff; other statuses fail at once.
func GetWithRetry(ctx context.Context, c *http.Client, u string, v any, attempts int, sleep func(time.Duration)) error {
	var err error
	for n := 0; n < attempts; n++ {
		err = getJSON(ctx, c, u, v)
		se, ok := err.(*StatusError)
		if err == nil || !ok || (se.Code != 429 && se.Code != 503) || n == attempts-1 {
			return err
		}
		wait := se.RetryAfter
		if wait == 0 {
			wait = time.Duration(100<<n) * time.Millisecond
		}
		sleep(wait)
	}
	return err
}
