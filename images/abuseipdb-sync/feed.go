package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math/rand"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

const (
	blacklistEndpoint = "https://api.abuseipdb.com/api/v2/blacklist"
	maxResponseBytes  = 64 << 20 // 64 MiB covers the 500k-entry premium tier
	// Per-entry allowance for the scaled cap below: the longest plaintext entry is
	// a 39-character IPv6 address plus a newline; 64 leaves room for CIDR suffixes.
	maxBytesPerEntry = 64
	minResponseBytes = 1 << 20
	maxAttempts      = 3
)

type FeedClient struct {
	apiKey            string
	limit             int
	confidenceMinimum int
	http              *http.Client
	log               *slog.Logger

	// endpoint and retryBase are test hooks; empty/zero use the defaults.
	endpoint  string
	retryBase time.Duration
}

// rateLimitError indicates the API daily limit has been reached. It is never
// retried inside the process; the regular synchronization interval governs the
// next attempt so the controller cannot hammer the API.
type rateLimitError struct {
	retryAfter time.Duration
	resetAt    time.Time
}

func (e *rateLimitError) Error() string {
	switch {
	case !e.resetAt.IsZero():
		return fmt.Sprintf("AbuseIPDB daily rate limit reached; window resets at %s", e.resetAt.UTC().Format(time.RFC3339))
	case e.retryAfter > 0:
		return fmt.Sprintf("AbuseIPDB daily rate limit reached; retry after %s", e.retryAfter)
	default:
		return "AbuseIPDB daily rate limit reached"
	}
}

type httpStatusError struct {
	status    int
	body      string
	retryable bool
}

func (e *httpStatusError) Error() string {
	return fmt.Sprintf("unexpected HTTP status %d from AbuseIPDB: %s", e.status, e.body)
}

// feedResponseError marks a response whose body is unusable (wrong content
// type, an error page or JSON payload, empty, or over the size limit). The
// request reached AbuseIPDB and counts against the daily quota, and the same
// request would get the same answer, so it is never retried in-process.
type feedResponseError struct{ err error }

func (e *feedResponseError) Error() string { return "invalid AbuseIPDB response: " + e.err.Error() }
func (e *feedResponseError) Unwrap() error { return e.err }

// answeredReadError marks a body that broke off (connection reset, EOF,
// timeout) after AbuseIPDB had already answered with a non-5xx status. That
// request has been counted against the daily quota, so it is not retried
// in-process (a cut-off 200 used to cost up to three of the five daily calls);
// the next interval tries again. errorReason still reports the underlying
// timeout/network cause.
type answeredReadError struct {
	status int
	err    error
}

func (e *answeredReadError) Error() string {
	return fmt.Sprintf("reading AbuseIPDB response body (status %d): %v", e.status, e.err)
}
func (e *answeredReadError) Unwrap() error { return e.err }

// responseTooLargeError is returned by readBounded when a body exceeds its
// limit.
type responseTooLargeError struct{ limit int64 }

func (e *responseTooLargeError) Error() string {
	return fmt.Sprintf("response body exceeds %d-byte limit (truncated)", e.limit)
}

// Fetch downloads the blacklist and returns the raw body and HTTP status. It
// retries transient failures (network errors, timeouts, 5xx) with bounded
// exponential backoff, and never retries rate limiting, other HTTP errors or
// an unusable response body, each of which would spend another call of the
// daily quota for the same answer.
func (c *FeedClient) Fetch(ctx context.Context) ([]byte, int, error) {
	rawEndpoint := c.endpoint
	if rawEndpoint == "" {
		rawEndpoint = blacklistEndpoint
	}
	endpoint, err := url.Parse(rawEndpoint)
	if err != nil {
		return nil, 0, err
	}
	q := endpoint.Query()
	q.Set("plaintext", "true")
	q.Set("limit", strconv.Itoa(c.limit))
	if c.confidenceMinimum > 0 {
		q.Set("confidenceMinimum", strconv.Itoa(c.confidenceMinimum))
	}
	endpoint.RawQuery = q.Encode()

	backoff := c.retryBase
	if backoff <= 0 {
		backoff = 2 * time.Second
	}
	var lastErr error
	var lastStatus int
	for attempt := 1; attempt <= maxAttempts; attempt++ {
		body, status, err := c.do(ctx, endpoint.String())
		lastStatus = status
		if err == nil {
			return body, status, nil
		}
		lastErr = err

		var rl *rateLimitError
		var hs *httpStatusError
		var fr *feedResponseError
		var ar *answeredReadError
		if errors.As(err, &rl) || errors.As(err, &fr) || errors.As(err, &ar) {
			return nil, status, err
		}
		if errors.As(err, &hs) && !hs.retryable {
			return nil, status, err
		}
		if attempt == maxAttempts {
			break
		}
		wait := backoff + time.Duration(rand.Int63n(int64(backoff/2+1)))
		c.log.Warn("retrying feed download", "attempt", attempt, "wait", wait.String(), "error", err)
		select {
		case <-time.After(wait):
		case <-ctx.Done():
			return nil, status, ctx.Err()
		}
		backoff *= 2
	}
	return nil, lastStatus, lastErr
}

func (c *FeedClient) do(ctx context.Context, rawURL string) ([]byte, int, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return nil, 0, err
	}
	req.Header.Set("Key", c.apiKey)
	req.Header.Set("Accept", "text/plain")
	req.Header.Set("User-Agent", "abuseipdb-sync/"+version)

	resp, err := c.http.Do(req)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()

	body, err := readBounded(resp.Body, c.maxBodyBytes())
	if err != nil {
		var tooLarge *responseTooLargeError
		if errors.As(err, &tooLarge) {
			return nil, resp.StatusCode, &feedResponseError{err}
		}
		if resp.StatusCode >= 500 {
			// Retried like any other 5xx answer.
			return nil, resp.StatusCode, err
		}
		return nil, resp.StatusCode, &answeredReadError{status: resp.StatusCode, err: err}
	}

	switch {
	case resp.StatusCode == http.StatusOK:
		if err := validateFeedBody(resp.Header.Get("Content-Type"), body); err != nil {
			return nil, resp.StatusCode, &feedResponseError{err}
		}
		return body, resp.StatusCode, nil
	case resp.StatusCode == http.StatusTooManyRequests:
		return nil, resp.StatusCode, parseRateLimit(resp.Header)
	case resp.StatusCode >= 500:
		return nil, resp.StatusCode, &httpStatusError{status: resp.StatusCode, body: bodySnippet(body), retryable: true}
	default:
		return nil, resp.StatusCode, &httpStatusError{status: resp.StatusCode, body: bodySnippet(body), retryable: false}
	}
}

// validateFeedBody rejects error pages, JSON error payloads and empty bodies
// before any parsing is attempted.
func validateFeedBody(contentType string, body []byte) error {
	ct := strings.ToLower(contentType)
	if ct != "" && !strings.Contains(ct, "text/plain") {
		return fmt.Errorf("unexpected content type %q (expected text/plain)", contentType)
	}
	trimmed := bytes.TrimSpace(body)
	if len(trimmed) == 0 {
		return errors.New("empty feed body")
	}
	switch trimmed[0] {
	case '<', '{', '[':
		return fmt.Errorf("unexpected response body (content-type %q): %.80q", contentType, trimmed)
	}
	return nil
}

func parseRateLimit(h http.Header) *rateLimitError {
	rl := &rateLimitError{}
	if v := strings.TrimSpace(h.Get("Retry-After")); v != "" {
		if secs, err := strconv.Atoi(v); err == nil && secs > 0 {
			rl.retryAfter = time.Duration(secs) * time.Second
		} else if t, err := http.ParseTime(v); err == nil {
			rl.retryAfter = time.Until(t)
		}
	}
	if v := strings.TrimSpace(h.Get("X-RateLimit-Reset")); v != "" {
		if epoch, err := strconv.ParseInt(v, 10, 64); err == nil && epoch > 0 {
			rl.resetAt = time.Unix(epoch, 0)
		}
	}
	return rl
}

func bodySnippet(body []byte) string {
	s := strings.TrimSpace(string(body))
	if len(s) > 200 {
		s = s[:200]
	}
	return s
}

// readBounded reads up to maxBytes from r and fails explicitly if the stream
// exceeds maxBytes instead of silently truncating (which could cut an IP/CIDR
// mid-line into a different valid address).
// maxBodyBytes scales the response cap to the configured entry limit: a
// 10k-entry feed is well under 1 MiB, but the fixed 64 MiB cap let a
// misbehaving response grow the 128 MiB pod past its limit before the clean
// "too large" error.
func (c *FeedClient) maxBodyBytes() int64 {
	n := int64(c.limit) * maxBytesPerEntry
	return min(max(n, minResponseBytes), maxResponseBytes)
}

func readBounded(r io.Reader, maxBytes int64) ([]byte, error) {
	data, err := io.ReadAll(io.LimitReader(r, maxBytes+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > maxBytes {
		return nil, &responseTooLargeError{limit: maxBytes}
	}
	return data, nil
}

// errorReason maps an error to a bounded metric label.
func errorReason(err error) string {
	if err == nil {
		return ""
	}
	if errors.Is(err, context.Canceled) {
		return "canceled"
	}
	var rl *rateLimitError
	if errors.As(err, &rl) {
		return "rate_limited"
	}
	var hs *httpStatusError
	if errors.As(err, &hs) {
		return "http"
	}
	// An unusable body is a bad payload, not a connectivity problem; it shares
	// the "parse" label with blacklist lines that fail validation.
	var fr *feedResponseError
	if errors.As(err, &fr) {
		return "parse"
	}
	var ar *answeredReadError
	if errors.As(err, &ar) {
		err = ar.err
	}
	var netErr net.Error
	if errors.Is(err, context.DeadlineExceeded) || (errors.As(err, &netErr) && netErr.Timeout()) || os.IsTimeout(err) {
		return "timeout"
	}
	return "network"
}
