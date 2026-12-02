// Package infra: L4 Go for infrastructure: an HTTP server with graceful shutdown, calls bounded by a context
// deadline, and error wrapping.
package infra

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"time"
)

// Serve runs srv on ln until ctx ends, then shuts down gracefully: it stops accepting, lets in-flight requests
// finish for up to grace, and returns. (In main, ctx comes from signal.NotifyContext(..., syscall.SIGTERM).)
func Serve(ctx context.Context, srv *http.Server, ln net.Listener, grace time.Duration) error {
	errc := make(chan error, 1)
	go func() { errc <- srv.Serve(ln) }()
	select {
	case err := <-errc:
		return err
	case <-ctx.Done():
	}
	sctx, cancel := context.WithTimeout(context.Background(), grace)
	defer cancel()
	if err := srv.Shutdown(sctx); err != nil {
		return fmt.Errorf("shutdown: %w", err)
	}
	if err := <-errc; !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

// ErrNotFound is a sentinel callers can test with errors.Is through any number of wraps.
var ErrNotFound = errors.New("not found")

// ConfigError carries detail callers can extract with errors.As.
type ConfigError struct {
	Key string
}

func (e *ConfigError) Error() string { return "bad config key " + e.Key }

// Lookup wraps errors with context while keeping them testable.
func Lookup(cfg map[string]string, key string) (string, error) {
	if key == "" {
		return "", fmt.Errorf("lookup: %w", &ConfigError{Key: "(empty)"})
	}
	v, ok := cfg[key]
	if !ok {
		return "", fmt.Errorf("lookup %q: %w", key, ErrNotFound)
	}
	return v, nil
}

// Fetch GETs url with the context's deadline; a slow server returns context.DeadlineExceeded wrapped.
func Fetch(ctx context.Context, client *http.Client, url string) (int, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return 0, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return 0, fmt.Errorf("fetch %s: %w", url, err)
	}
	defer resp.Body.Close()
	return resp.StatusCode, nil
}
