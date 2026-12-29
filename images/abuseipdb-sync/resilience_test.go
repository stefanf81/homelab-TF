package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/rest"
)

func discardLogger() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

// --- AbuseIPDB feed retries -------------------------------------------------

func TestFetchDoesNotRetryUnusableBody(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		calls.Add(1)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"errors":[{"detail":"maintenance"}]}`))
	}))
	defer srv.Close()

	feed := &FeedClient{apiKey: "k", limit: 10, http: srv.Client(), log: discardLogger(), endpoint: srv.URL, retryBase: time.Millisecond}
	_, status, err := feed.Fetch(context.Background())
	if err == nil {
		t.Fatal("expected an error for a JSON body")
	}
	if got := calls.Load(); got != 1 {
		t.Fatalf("unusable body was requested %d times, want 1 (each call spends daily quota)", got)
	}
	if status != http.StatusOK {
		t.Fatalf("status = %d, want 200", status)
	}
	if got := errorReason(err); got != "parse" {
		t.Fatalf("errorReason = %q, want parse", got)
	}
}

// A body that breaks off after AbuseIPDB answered 200 was already counted
// against the daily quota: it must not be retried in-process.
func TestFetchDoesNotRetryBodyCutOffAfter200(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		calls.Add(1)
		w.Header().Set("Content-Type", "text/plain")
		w.Header().Set("Content-Length", "1000")
		_, _ = w.Write([]byte("198.51.100.7\n")) // short write: the server drops the connection
	}))
	defer srv.Close()

	feed := &FeedClient{apiKey: "k", limit: 10, http: srv.Client(), log: discardLogger(), endpoint: srv.URL, retryBase: time.Millisecond}
	_, status, err := feed.Fetch(context.Background())
	if err == nil {
		t.Fatal("expected an error for a truncated body")
	}
	if got := calls.Load(); got != 1 {
		t.Fatalf("truncated 200 was requested %d times, want 1 (each call spends daily quota)", got)
	}
	if status != http.StatusOK {
		t.Fatalf("status = %d, want 200", status)
	}
	if got := errorReason(err); got != "network" {
		t.Fatalf("errorReason = %q, want network", got)
	}
}

func TestFetchDoesNotRetryBodyTimeoutAfter200(t *testing.T) {
	var calls atomic.Int32
	release := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.Header().Set("Content-Type", "text/plain")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("198.51.100.7\n"))
		w.(http.Flusher).Flush()
		select { // stall the rest of the body past the client timeout
		case <-release:
		case <-r.Context().Done():
		}
	}))
	defer srv.Close()
	defer close(release)

	client := srv.Client()
	client.Timeout = 200 * time.Millisecond
	feed := &FeedClient{apiKey: "k", limit: 10, http: client, log: discardLogger(), endpoint: srv.URL, retryBase: time.Millisecond}
	_, _, err := feed.Fetch(context.Background())
	if err == nil {
		t.Fatal("expected a timeout reading the body")
	}
	if got := calls.Load(); got != 1 {
		t.Fatalf("stalled 200 was requested %d times, want 1", got)
	}
	if got := errorReason(err); got != "timeout" {
		t.Fatalf("errorReason = %q, want timeout (err: %v)", got, err)
	}
}

// A 5xx is retried whether or not its body arrives intact.
func TestFetchRetriesServerErrorWithBrokenBody(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if calls.Add(1) == 1 {
			w.Header().Set("Content-Length", "1000")
			w.WriteHeader(http.StatusBadGateway)
			_, _ = w.Write([]byte("bad gateway"))
			return
		}
		w.Header().Set("Content-Type", "text/plain")
		_, _ = w.Write([]byte("198.51.100.7\n"))
	}))
	defer srv.Close()

	feed := &FeedClient{apiKey: "k", limit: 10, http: srv.Client(), log: discardLogger(), endpoint: srv.URL, retryBase: time.Millisecond}
	if _, _, err := feed.Fetch(context.Background()); err != nil {
		t.Fatalf("Fetch: %v", err)
	}
	if got := calls.Load(); got != 2 {
		t.Fatalf("calls = %d, want 2 (the broken 502 is retried)", got)
	}
}

func TestFetchRetriesServerErrors(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if calls.Add(1) == 1 {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.Header().Set("Content-Type", "text/plain")
		_, _ = w.Write([]byte("198.51.100.7\n"))
	}))
	defer srv.Close()

	feed := &FeedClient{apiKey: "k", limit: 10, http: srv.Client(), log: discardLogger(), endpoint: srv.URL, retryBase: time.Millisecond}
	body, _, err := feed.Fetch(context.Background())
	if err != nil {
		t.Fatalf("Fetch: %v", err)
	}
	if calls.Load() != 2 || strings.TrimSpace(string(body)) != "198.51.100.7" {
		t.Fatalf("calls=%d body=%q, want 2 calls and the second body", calls.Load(), body)
	}
}

func TestReadBoundedOverflowIsTyped(t *testing.T) {
	_, err := readBounded(strings.NewReader("12345"), 4)
	var tooLarge *responseTooLargeError
	if err == nil || !errors.As(err, &tooLarge) {
		t.Fatalf("want *responseTooLargeError, got %v", err)
	}
}

func TestFeedErrorReasonTimeout(t *testing.T) {
	var netErr net.Error = &net.OpError{Op: "dial", Err: os.ErrDeadlineExceeded}
	if got := errorReason(fmt.Errorf("dial: %w", netErr)); got != "timeout" {
		t.Fatalf("errorReason = %q, want timeout", got)
	}
}

func TestFetchDoesNotFollowCrossHostRedirect(t *testing.T) {
	var redirected atomic.Bool
	destination := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		redirected.Store(true)
		w.WriteHeader(http.StatusNoContent)
	}))
	defer destination.Close()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Location", strings.Replace(destination.URL, "127.0.0.1", "localhost", 1))
		w.WriteHeader(http.StatusFound)
	}))
	defer srv.Close()

	// Use the client constructor main() uses (no redirects, bounded timeout).
	feed := &FeedClient{apiKey: "secret-api-key", limit: 10, http: newHTTPClient(time.Second), log: discardLogger(), endpoint: srv.URL}
	_, status, err := feed.Fetch(context.Background())
	if err == nil || status != http.StatusFound {
		t.Fatalf("status=%d err=%v, want 302 and a non-retryable HTTP error", status, err)
	}
	if redirected.Load() {
		t.Fatal("client contacted the redirect destination")
	}
	if reason := errorReason(err); reason != "http" {
		t.Fatalf("errorReason = %q, want http", reason)
	}
}

func TestShutdownWaitsForWorkers(t *testing.T) {
	var workers sync.WaitGroup
	workers.Add(1)
	release := make(chan struct{})
	defer close(release)
	go func() {
		defer workers.Done()
		<-release
	}()
	deadline, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	if err := shutdownWorkers(deadline, &http.Server{}, &workers); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("shutdown with blocked worker: got %v, want deadline exceeded", err)
	}
}

func TestShutdownCompletesAfterWorkerCleanup(t *testing.T) {
	var workers sync.WaitGroup
	workers.Add(1)
	cleaned := make(chan struct{})
	go func() {
		defer workers.Done()
		close(cleaned)
	}()
	deadline, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if err := shutdownWorkers(deadline, &http.Server{}, &workers); err != nil {
		t.Fatal(err)
	}
	select {
	case <-cleaned:
	default:
		t.Fatal("shutdown returned before worker cleanup")
	}
}

// --- Cloudflare retries -----------------------------------------------------

func cfOK(w http.ResponseWriter, result any) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{"success": true, "result": result})
}

func cfFail(w http.ResponseWriter, status int) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]any{"success": false, "errors": []map[string]any{{"code": 1, "message": "boom"}}})
}

func TestCloudflareRetriesTransientGet(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if calls.Add(1) == 1 {
			cfFail(w, http.StatusBadGateway)
			return
		}
		cfOK(w, []map[string]any{{"id": "list-1", "name": "abuseipdb", "kind": "ip"}})
	}))
	defer srv.Close()

	c := testCloudflareClient(t, srv, 0)
	id, err := c.EnsureList(context.Background())
	if err != nil || id != "list-1" {
		t.Fatalf("EnsureList = %q, %v; want list-1 after one retry", id, err)
	}
	if calls.Load() != 2 {
		t.Fatalf("calls = %d, want 2", calls.Load())
	}
}

func TestCloudflareDoesNotRetryPostOrClientErrors(t *testing.T) {
	var posts, gets atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			posts.Add(1)
			cfFail(w, http.StatusServiceUnavailable)
			return
		}
		gets.Add(1)
		cfOK(w, []any{}) // no list yet -> EnsureList creates one
	}))
	defer srv.Close()

	c := testCloudflareClient(t, srv, 0)
	if _, err := c.EnsureList(context.Background()); err == nil {
		t.Fatal("expected list creation to fail")
	}
	if posts.Load() != 1 {
		t.Fatalf("POST attempts = %d, want 1 (creation must not be repeated)", posts.Load())
	}

	var forbidden atomic.Int32
	srv403 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		forbidden.Add(1)
		cfFail(w, http.StatusForbidden)
	}))
	defer srv403.Close()
	if _, err := testCloudflareClient(t, srv403, 0).EnsureList(context.Background()); err == nil {
		t.Fatal("expected 403 to fail")
	}
	if forbidden.Load() != 1 {
		t.Fatalf("403 attempts = %d, want 1", forbidden.Load())
	}
}

// --- Stale fail-open clearing ----------------------------------------------

func TestClearBackoffSchedule(t *testing.T) {
	var b clearBackoff
	now := time.Unix(0, 0)
	want := []time.Duration{time.Minute, 2 * time.Minute, 4 * time.Minute, 8 * time.Minute, 16 * time.Minute, 30 * time.Minute, 30 * time.Minute}
	for i, w := range want {
		if got := b.failed(now); got != w {
			t.Fatalf("failure %d: delay %s, want %s", i+1, got, w)
		}
	}
	if b.ready(now.Add(29 * time.Minute)) {
		t.Fatal("ready before the backoff elapsed")
	}
	if !b.ready(now.Add(30 * time.Minute)) {
		t.Fatal("not ready after the backoff elapsed")
	}
	b.reset()
	if !b.ready(now) {
		t.Fatal("not ready after reset")
	}
}

func staleCloudflareApp(t *testing.T, srv *httptest.Server) *App {
	t.Helper()
	return &App{
		cfg: &Config{MaxStaleAge: 24 * time.Hour, StaleBehavior: staleBehaviorFailOpen},
		log: discardLogger(),
		cf:  testCloudflareClient(t, srv, 0),
		// Cloudflare sink stale; Cilium has no recorded success so its clear is skipped.
		cfLastSuccess: time.Now().Add(-25 * time.Hour),
	}
}

func TestStaleCloudflareClearBacksOffAfterFailure(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		calls.Add(1)
		cfFail(w, http.StatusInternalServerError)
	}))
	defer srv.Close()

	app := staleCloudflareApp(t, srv)
	ctx := context.Background()

	app.updateCloudflareStaleness(ctx)
	first := calls.Load()
	if first != cloudflareMaxAttempts {
		t.Fatalf("first clear made %d requests, want %d (one call, retried)", first, cloudflareMaxAttempts)
	}
	app.updateCloudflareStaleness(ctx)
	if calls.Load() != first {
		t.Fatalf("clear retried immediately (%d requests); want it held back by the backoff", calls.Load()-first)
	}
	app.mu.Lock()
	app.cfClearRetry.next = time.Now().Add(-time.Second)
	app.mu.Unlock()
	app.updateCloudflareStaleness(ctx)
	if calls.Load() != 2*first {
		t.Fatalf("clear was not retried once the backoff elapsed (requests=%d)", calls.Load())
	}
	if app.staleCFCleared {
		t.Fatal("staleCFCleared set although every clear failed")
	}
}

func TestStaleTickSkipsWhileSinkOperationRuns(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		switch {
		case r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/rules/lists"):
			cfOK(w, []map[string]any{{"id": "list-1", "name": "abuseipdb", "kind": "ip"}})
		case r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/items"):
			cfOK(w, []any{})
		default:
			cfOK(w, map[string]any{"id": "rs-1", "rules": []map[string]any{{"id": "r1", "ref": "abuseipdb", "action": "block", "expression": "ip.src in $abuseipdb", "enabled": true}}})
		}
	}))
	defer srv.Close()

	app := staleCloudflareApp(t, srv)
	ctx := context.Background()

	app.opMu.Lock() // a synchronization is in flight
	app.staleTick(ctx)
	if calls.Load() != 0 || app.staleCFCleared {
		t.Fatalf("stale tick touched the sink during a synchronization (requests=%d)", calls.Load())
	}
	app.opMu.Unlock()

	app.staleTick(ctx)
	if !app.staleCFCleared {
		t.Fatal("stale tick did not clear the stale sink once the synchronization finished")
	}
}

// --- Startup delay and shrink guard ----------------------------------------

func TestInitialSyncDelayUsesOlderSink(t *testing.T) {
	now := time.Date(2026, 11, 12, 12, 0, 0, 0, time.UTC)
	sample := mustPrefixes(t, "8.8.8.8/32")
	state := &GroupState{Exists: true, Prefixes: sample, LastSuccess: now.Add(-1 * time.Hour), CloudflareLastSuccess: now.Add(-20 * time.Hour)}
	if got := initialSyncDelay(now, state, 6*time.Hour, 1, true); got != 0 {
		t.Fatalf("Cloudflare 20h behind: want immediate sync, got %s", got)
	}
	state.CloudflareLastSuccess = now.Add(-2 * time.Hour)
	if got := initialSyncDelay(now, state, 6*time.Hour, 1, true); got != 4*time.Hour {
		t.Fatalf("older sink 2h: want 4h, got %s", got)
	}
	if got := initialSyncDelay(now, state, 6*time.Hour, 1, false); got != 5*time.Hour {
		t.Fatalf("Cloudflare disabled: want 5h from the Cilium sink, got %s", got)
	}
}

func TestCurrentListStale(t *testing.T) {
	now := time.Now()
	if currentListStale(time.Time{}, now, time.Hour) {
		t.Fatal("unknown last success must not count as stale")
	}
	if currentListStale(now.Add(-30*time.Minute), now, time.Hour) {
		t.Fatal("fresh list reported stale")
	}
	if !currentListStale(now.Add(-2*time.Hour), now, time.Hour) {
		t.Fatal("old list not reported stale")
	}
}

// fakeCCGServer serves the single CiliumCIDRGroup endpoint the synchronizer
// uses (get, create, update) so the real dynamic client can be exercised.
type fakeCCGServer struct {
	mu       sync.Mutex
	obj      map[string]any
	rv       int
	requests map[string]int // by HTTP method
}

func (f *fakeCCGServer) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	w.Header().Set("Content-Type", "application/json")
	if f.requests == nil {
		f.requests = map[string]int{}
	}
	f.requests[r.Method]++
	notFound := func() {
		w.WriteHeader(http.StatusNotFound)
		_ = json.NewEncoder(w).Encode(map[string]any{"kind": "Status", "apiVersion": "v1", "status": "Failure", "reason": "NotFound", "code": 404})
	}
	switch r.Method {
	case http.MethodGet:
		if f.obj == nil {
			notFound()
			return
		}
		_ = json.NewEncoder(w).Encode(f.obj)
	case http.MethodPost, http.MethodPut:
		var obj map[string]any
		if err := json.NewDecoder(r.Body).Decode(&obj); err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		if r.Method == http.MethodPost && f.obj != nil {
			w.WriteHeader(http.StatusConflict)
			_ = json.NewEncoder(w).Encode(map[string]any{"kind": "Status", "apiVersion": "v1", "status": "Failure", "reason": "AlreadyExists", "code": 409})
			return
		}
		if r.Method == http.MethodPut && f.obj != nil {
			sent, _ := obj["metadata"].(map[string]any)["resourceVersion"].(string)
			if sent != f.obj["metadata"].(map[string]any)["resourceVersion"] {
				w.WriteHeader(http.StatusConflict)
				_ = json.NewEncoder(w).Encode(map[string]any{"kind": "Status", "apiVersion": "v1", "status": "Failure", "reason": "Conflict", "code": 409})
				return
			}
		}
		f.rv++
		obj["metadata"].(map[string]any)["resourceVersion"] = fmt.Sprint(f.rv)
		f.obj = obj
		_ = json.NewEncoder(w).Encode(obj)
	case http.MethodPatch:
		// JSON merge patch of metadata only (what MergeAnnotations sends), with the
		// resourceVersion precondition the API server applies.
		if f.obj == nil {
			notFound()
			return
		}
		var patch struct {
			Metadata struct {
				ResourceVersion string            `json:"resourceVersion"`
				Annotations     map[string]string `json:"annotations"`
			} `json:"metadata"`
		}
		if err := json.NewDecoder(r.Body).Decode(&patch); err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		meta := f.obj["metadata"].(map[string]any)
		if rv := patch.Metadata.ResourceVersion; rv != "" && rv != meta["resourceVersion"] {
			w.WriteHeader(http.StatusConflict)
			_ = json.NewEncoder(w).Encode(map[string]any{"kind": "Status", "apiVersion": "v1", "status": "Failure", "reason": "Conflict", "code": 409})
			return
		}
		ann, _ := meta["annotations"].(map[string]any)
		if ann == nil {
			ann = map[string]any{}
		}
		for k, v := range patch.Metadata.Annotations {
			ann[k] = v
		}
		meta["annotations"] = ann
		f.rv++
		meta["resourceVersion"] = fmt.Sprint(f.rv)
		_ = json.NewEncoder(w).Encode(f.obj)
	default:
		w.WriteHeader(http.StatusMethodNotAllowed)
	}
}

func (f *fakeCCGServer) entries(t *testing.T) int {
	t.Helper()
	f.mu.Lock()
	defer f.mu.Unlock()
	u := &unstructured.Unstructured{Object: f.obj}
	cidrs, _, _ := unstructured.NestedStringSlice(u.Object, "spec", "externalCIDRs")
	return len(cidrs)
}

// shrinkScenario prepares a managed group of 200 entries whose last success
// was lastSuccessAge ago, and a feed that now returns 50 entries (a 75%
// shrink, above the 50% guard).
func shrinkScenario(t *testing.T, lastSuccessAge time.Duration) (*App, *fakeCCGServer, *atomic.Int32) {
	t.Helper()
	var feedCalls atomic.Int32
	var feedBody strings.Builder
	for i := 1; i <= 50; i++ {
		fmt.Fprintf(&feedBody, "45.33.32.%d\n", i)
	}
	feedSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		feedCalls.Add(1)
		w.Header().Set("Content-Type", "text/plain")
		_, _ = w.Write([]byte(feedBody.String()))
	}))
	t.Cleanup(feedSrv.Close)

	last := time.Now().Add(-lastSuccessAge).UTC()
	previous := make([]any, 0, 200)
	for i := 0; i < 200; i++ {
		previous = append(previous, fmt.Sprintf("45.33.33.%d/32", i))
	}
	ccgSrv := &fakeCCGServer{rv: 1, obj: map[string]any{
		"apiVersion": "cilium.io/v2",
		"kind":       "CiliumCIDRGroup",
		"metadata": map[string]any{
			"name":            "abuseipdb",
			"resourceVersion": "1",
			"labels":          map[string]any{managedByLabel: managedByName},
			"annotations":     map[string]any{annotationLastOK: last.Format(time.RFC3339)},
		},
		"spec": map[string]any{"externalCIDRs": previous},
	}}
	kube := httptest.NewServer(ccgSrv)
	t.Cleanup(kube.Close)
	dyn, err := dynamic.NewForConfig(&rest.Config{Host: kube.URL})
	if err != nil {
		t.Fatalf("dynamic client: %v", err)
	}

	dir := t.TempDir()
	logger := discardLogger()
	app := &App{
		cfg: &Config{
			CIDRGroupName:    "abuseipdb",
			ExceptionsFile:   filepath.Join(dir, "exceptions.txt"),
			ProtectedFile:    filepath.Join(dir, "protected.txt"),
			MaxStaleAge:      24 * time.Hour,
			StaleBehavior:    staleBehaviorFailOpen,
			MinEntries:       1,
			MaxShrinkPercent: 50,
		},
		log:         logger,
		feed:        &FeedClient{apiKey: "k", limit: 100, http: feedSrv.Client(), log: logger, endpoint: feedSrv.URL},
		ccg:         &CIDRGroupClient{client: dyn, log: logger},
		lastSuccess: last,
	}
	return app, ccgSrv, &feedCalls
}

func TestShrinkGuardRejectsWhileCurrentListIsFresh(t *testing.T) {
	app, ccg, _ := shrinkScenario(t, 2*time.Hour)
	if err := app.syncOnce(context.Background()); err == nil || !strings.Contains(err.Error(), "shrank") {
		t.Fatalf("want shrink-guard rejection, got %v", err)
	}
	if got := ccg.entries(t); got != 200 {
		t.Fatalf("group has %d entries, want the 200 kept", got)
	}
}

func TestShrinkGuardBypassedWhenCurrentListIsStale(t *testing.T) {
	app, ccg, feedCalls := shrinkScenario(t, 25*time.Hour)
	// Simulate a failed startup read: this synchronization is the first
	// chance to recover the persisted timestamp.
	app.lastSuccess = time.Time{}
	if err := app.syncOnce(context.Background()); err != nil {
		t.Fatalf("syncOnce: %v", err)
	}
	if got := ccg.entries(t); got != 50 {
		t.Fatalf("group has %d entries, want the fresh 50 applied (not cleared, not kept)", got)
	}
	if feedCalls.Load() != 1 {
		t.Fatalf("feed calls = %d, want 1", feedCalls.Load())
	}
	if time.Since(app.lastSuccess) > time.Minute {
		t.Fatal("lastSuccess not refreshed by the accepted sync")
	}
}

func TestStaleTickRecoversTimestampsWithoutSync(t *testing.T) {
	app, ccg, feedCalls := shrinkScenario(t, 25*time.Hour)
	app.lastSuccess = time.Time{}
	ctx := context.Background()
	if err := app.ccg.MergeAnnotations(ctx, "abuseipdb", map[string]string{
		annotationCloudflareOK: time.Now().Add(-30 * time.Hour).UTC().Format(time.RFC3339),
	}); err != nil {
		t.Fatal(err)
	}

	app.staleTick(ctx)
	if app.lastSuccess.IsZero() || app.cfLastSuccess.IsZero() {
		t.Fatal("age tick did not recover persisted timestamps")
	}
	if got := ccg.entries(t); got != 0 || !app.staleCleared {
		t.Fatalf("age tick did not clear the recovered stale list: %d entries", got)
	}
	if got := feedCalls.Load(); got != 0 {
		t.Fatalf("age tick spent %d feed requests", got)
	}
}

func TestStaleClearDoesNotOverwriteConcurrentRefresh(t *testing.T) {
	app, ccg, _ := shrinkScenario(t, 25*time.Hour)
	ctx := context.Background()
	state, err := app.ccg.Get(ctx, "abuseipdb") // cache the stale version
	if err != nil {
		t.Fatal(err)
	}
	app.recoverGroupState(state, time.Now())
	other := &CIDRGroupClient{client: app.ccg.client, log: app.log}
	fresh := time.Now().UTC().Truncate(time.Second)
	if _, err := other.Apply(ctx, "abuseipdb", state.Prefixes, fresh); err != nil {
		t.Fatal(err)
	}

	app.staleTick(ctx)
	if got := ccg.entries(t); got != len(state.Prefixes) || app.staleCleared {
		t.Fatalf("stale clear overwrote the refreshed group: %d entries", got)
	}
	if !app.lastSuccess.Equal(fresh) {
		t.Fatalf("last success = %v, want the concurrent writer's %v", app.lastSuccess, fresh)
	}
}

func TestApplyDoesNotReplayListAfterConcurrentRefresh(t *testing.T) {
	app, ccg, _ := shrinkScenario(t, 25*time.Hour)
	ctx := context.Background()
	if _, err := app.ccg.Get(ctx, "abuseipdb"); err != nil {
		t.Fatal(err)
	}
	other := &CIDRGroupClient{client: app.ccg.client, log: app.log}
	fresh := mustPrefixes(t, "45.33.33.1/32\n45.33.33.2/32")
	if _, err := other.Apply(ctx, "abuseipdb", fresh, time.Now()); err != nil {
		t.Fatal(err)
	}

	if _, err := app.ccg.Apply(ctx, "abuseipdb", mustPrefixes(t, "45.33.32.1/32"), time.Now()); !errors.Is(err, errCIDRGroupChanged) {
		t.Fatalf("want rejection of a list computed against an older snapshot, got %v", err)
	}
	if got := ccg.entries(t); got != len(fresh) {
		t.Fatalf("previous writer's list has %d entries, want %d", got, len(fresh))
	}
}

func TestSyncSkipsFeedWhenLoadedProtectionDisappears(t *testing.T) {
	app, _, feedCalls := syncScenario(t, 0)
	file := app.cfg.ProtectedFile
	protected := []byte("45.33.32.0/24\n")
	if err := os.WriteFile(file, protected, 0600); err != nil {
		t.Fatal(err)
	}
	if err := app.reloadFilters(); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(file); err != nil {
		t.Fatal(err)
	}
	if err := app.syncOnce(context.Background()); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("want missing filter error, got %v", err)
	}
	if got := feedCalls.Load(); got != 0 {
		t.Fatalf("sync fetched feed %d times without the protected ranges", got)
	}
	if err := os.WriteFile(file, nil, 0600); err != nil {
		t.Fatal(err)
	}
	if err := app.syncOnce(context.Background()); err != nil {
		t.Fatalf("sync after restoring the filter as an empty file: %v", err)
	}
}

func TestLoadConfigRejectsExplicitMissingFilter(t *testing.T) {
	t.Setenv("ABUSEIPDB_API_KEY", "synthetic")
	t.Setenv("ABUSEIPDB_PROTECTED_FILE", filepath.Join(t.TempDir(), "missing-cidrs.txt"))
	if _, err := LoadConfig(); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("want an error for an explicitly configured missing file, got %v", err)
	}
}

// failingGets answers the first n GET requests with 503 and then delegates.
type failingGets struct {
	next http.Handler
	n    atomic.Int32
	seen atomic.Int32
}

func (f *failingGets) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method == http.MethodGet && f.seen.Add(1) <= f.n.Load() {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusServiceUnavailable)
		_ = json.NewEncoder(w).Encode(map[string]any{"kind": "Status", "apiVersion": "v1", "status": "Failure", "reason": "ServiceUnavailable", "code": 503})
		return
	}
	f.next.ServeHTTP(w, r)
}

// syncScenario is a managed group of 50 entries and a feed returning the same
// 50, with the apiserver failing the first failGets GET requests.
func syncScenario(t *testing.T, failGets int32) (*App, *failingGets, *atomic.Int32) {
	t.Helper()
	var feedCalls atomic.Int32
	var feedBody strings.Builder
	previous := make([]any, 0, 50)
	for i := 1; i <= 50; i++ {
		fmt.Fprintf(&feedBody, "45.33.32.%d\n", i)
		previous = append(previous, fmt.Sprintf("45.33.32.%d/32", i))
	}
	feedSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		feedCalls.Add(1)
		w.Header().Set("Content-Type", "text/plain")
		_, _ = w.Write([]byte(feedBody.String()))
	}))
	t.Cleanup(feedSrv.Close)

	ccg := &fakeCCGServer{rv: 1, obj: map[string]any{
		"apiVersion": "cilium.io/v2",
		"kind":       "CiliumCIDRGroup",
		"metadata": map[string]any{
			"name":            "abuseipdb",
			"resourceVersion": "1",
			"labels":          map[string]any{managedByLabel: managedByName},
		},
		"spec": map[string]any{"externalCIDRs": previous},
	}}
	flaky := &failingGets{next: ccg}
	flaky.n.Store(failGets)
	kube := httptest.NewServer(flaky)
	t.Cleanup(kube.Close)
	dyn, err := dynamic.NewForConfig(&rest.Config{Host: kube.URL})
	if err != nil {
		t.Fatalf("dynamic client: %v", err)
	}
	dir := t.TempDir()
	logger := discardLogger()
	app := &App{
		cfg: &Config{
			CIDRGroupName:    "abuseipdb",
			ExceptionsFile:   filepath.Join(dir, "exceptions.txt"),
			ProtectedFile:    filepath.Join(dir, "protected.txt"),
			MaxStaleAge:      24 * time.Hour,
			StaleBehavior:    staleBehaviorRetain,
			MinEntries:       1,
			MaxShrinkPercent: 50,
		},
		log:  logger,
		feed: &FeedClient{apiKey: "k", limit: 100, http: feedSrv.Client(), log: logger, endpoint: feedSrv.URL, retryBase: time.Millisecond},
		ccg:  &CIDRGroupClient{client: dyn, log: logger, retryBase: time.Millisecond},
	}
	return app, flaky, &feedCalls
}

// The feed call spends daily quota; it must not be made when the current group
// cannot be read, because the downloaded list could not be applied.
func TestSyncSkipsFeedWhenGroupUnreadable(t *testing.T) {
	app, flaky, feedCalls := syncScenario(t, 1000)
	if err := app.syncOnce(context.Background()); err == nil {
		t.Fatal("expected the sync to fail while the apiserver is unavailable")
	}
	if got := feedCalls.Load(); got != 0 {
		t.Fatalf("feed was called %d times with an unreadable CIDR group, want 0", got)
	}
	if got := flaky.seen.Load(); got != cidrGroupGetAttempts {
		t.Fatalf("CIDR group GETs = %d, want %d (bounded retry)", got, cidrGroupGetAttempts)
	}
}

func TestSyncRetriesTransientGroupReadError(t *testing.T) {
	app, _, feedCalls := syncScenario(t, 1)
	if err := app.syncOnce(context.Background()); err != nil {
		t.Fatalf("sync after one transient apiserver error: %v", err)
	}
	if got := feedCalls.Load(); got != 1 {
		t.Fatalf("feed calls = %d, want 1", got)
	}
}

// statefulCloudflare keeps the managed list's items, completes bulk replaces
// immediately, and answers every ruleset request with ruleStatus (the WAF rule
// check), e.g. 403 for a token without zone ruleset permissions.
type statefulCloudflare struct {
	mu         sync.Mutex
	items      []string
	puts       int
	ruleStatus int
}

func (f *statefulCloudflare) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	switch {
	case r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/rules/lists"):
		cfOK(w, []map[string]any{{"id": "list-1", "name": "abuseipdb", "kind": "ip"}})
	case r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/items"):
		out := make([]map[string]string, 0, len(f.items))
		for _, ip := range f.items {
			out = append(out, map[string]string{"ip": ip})
		}
		cfOK(w, out)
	case r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, "/items"):
		var in []map[string]string
		if err := json.NewDecoder(r.Body).Decode(&in); err != nil {
			cfFail(w, http.StatusBadRequest)
			return
		}
		f.items = f.items[:0]
		for _, it := range in {
			f.items = append(f.items, it["ip"])
		}
		f.puts++
		cfOK(w, map[string]any{}) // no operation_id: applied synchronously
	default:
		cfFail(w, f.ruleStatus)
	}
}

func (f *statefulCloudflare) state() (int, int) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.items), f.puts
}

// A failing WAF rule check must not make the fail-open clear count as failed:
// it used to be retried (and the list emptied again) forever.
func TestStaleCloudflareClearSucceedsWhenRuleCheckFails(t *testing.T) {
	cf := &statefulCloudflare{items: []string{"198.51.100.7", "198.51.100.8"}, ruleStatus: http.StatusForbidden}
	srv := httptest.NewServer(cf)
	defer srv.Close()
	app := staleCloudflareApp(t, srv)
	ctx := context.Background()

	app.updateCloudflareStaleness(ctx)
	if n, _ := cf.state(); n != 0 || !app.staleCFCleared {
		t.Fatalf("stale clear: items=%d cleared=%v, want 0 and true", n, app.staleCFCleared)
	}
	_, puts := cf.state()
	app.updateCloudflareStaleness(ctx)
	if _, again := cf.state(); again != puts {
		t.Fatalf("cleared list was replaced again (%d -> %d PUTs)", puts, again)
	}
}

// When the list is replaced but the rule check fails, the list holds fresh data:
// its freshness must be recorded so the stale check does not empty it again.
func TestCloudflareRuleFailureKeepsFreshListFresh(t *testing.T) {
	app, _, _ := syncScenario(t, 0)
	cf := &statefulCloudflare{ruleStatus: http.StatusForbidden}
	srv := httptest.NewServer(cf)
	defer srv.Close()
	app.cf = testCloudflareClient(t, srv, 0)
	app.cfLastSuccess = time.Now().Add(-25 * time.Hour) // the edge list is stale
	app.cfg.StaleBehavior = staleBehaviorFailOpen

	if err := app.syncOnce(context.Background()); err == nil {
		t.Fatal("expected the sync to report the failed rule check")
	}
	if n, _ := cf.state(); n != 50 {
		t.Fatalf("Cloudflare list has %d items after the sync, want 50", n)
	}
	if age := time.Since(app.cfLastSuccess); age > time.Minute {
		t.Fatalf("list freshness not recorded (last success %s ago)", age.Round(time.Second))
	}
	app.updateCloudflareStaleness(context.Background())
	if n, _ := cf.state(); n != 50 || app.staleCFCleared {
		t.Fatalf("fresh list was cleared by the stale check (items=%d)", n)
	}
}

// syncScenarioWithCloudflare is syncScenario with a healthy Cloudflare sink, so
// one sync exercises the read, the Cilium write and the annotation write.
func syncScenarioWithCloudflare(t *testing.T) (*App, *fakeCCGServer) {
	t.Helper()
	app, flaky, _ := syncScenario(t, 0)
	cf := &statefulCloudflare{ruleStatus: http.StatusOK}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.Contains(r.URL.Path, "/rulesets") {
			cfOK(w, map[string]any{"id": "rs-1", "rules": []map[string]any{{"id": "r1", "ref": "abuseipdb", "action": "block", "expression": "ip.src in $abuseipdb", "enabled": true}}})
			return
		}
		cf.ServeHTTP(w, r)
	}))
	t.Cleanup(srv.Close)
	app.cf = testCloudflareClient(t, srv, 0)
	return app, flaky.next.(*fakeCCGServer)
}

// One sync reads the 190 KiB group once and writes it once; the Cloudflare
// timestamp is a small patch (it used to be 3 GETs and 2 full PUTs).
func TestSyncReadsTheGroupOnceAndPatchesAnnotations(t *testing.T) {
	app, ccg := syncScenarioWithCloudflare(t)
	if err := app.syncOnce(context.Background()); err != nil {
		t.Fatalf("syncOnce: %v", err)
	}
	ccg.mu.Lock()
	got := map[string]int{"GET": ccg.requests["GET"], "PUT": ccg.requests["PUT"], "PATCH": ccg.requests["PATCH"]}
	ann := ccg.obj["metadata"].(map[string]any)["annotations"].(map[string]any)
	ccg.mu.Unlock()
	if want := map[string]int{"GET": 1, "PUT": 1, "PATCH": 1}; fmt.Sprint(got) != fmt.Sprint(want) {
		t.Fatalf("apiserver requests per sync = %v, want %v", got, want)
	}
	if ann[annotationCloudflareOK] == nil || ann[annotationLastOK] == nil {
		t.Fatalf("success annotations not persisted: %v", ann)
	}
}

// A change to the group between the cached read and a write must not be
// overwritten: the stale resourceVersion is rejected and the write retried on a
// fresh read.
func TestStaleCachedGroupIsRereadOnConflict(t *testing.T) {
	app, ccg := syncScenarioWithCloudflare(t)
	ctx := context.Background()
	if _, err := app.ccg.Get(ctx, "abuseipdb"); err != nil { // fills the cache
		t.Fatalf("Get: %v", err)
	}
	bump := func() { // someone else writes the group
		ccg.mu.Lock()
		defer ccg.mu.Unlock()
		ccg.rv++
		meta := ccg.obj["metadata"].(map[string]any)
		meta["resourceVersion"] = fmt.Sprint(ccg.rv)
		ann, _ := meta["annotations"].(map[string]any)
		if ann == nil {
			ann = map[string]any{}
			meta["annotations"] = ann
		}
		ann["other.example/keep"] = "yes"
	}
	bump()
	if _, err := app.ccg.Apply(ctx, "abuseipdb", mustPrefixes(t, "45.33.32.1/32"), time.Now()); err != nil {
		t.Fatalf("Apply after a concurrent change: %v", err)
	}
	ccg.mu.Lock()
	annotation := ccg.obj["metadata"].(map[string]any)["annotations"].(map[string]any)["other.example/keep"]
	ccg.mu.Unlock()
	if annotation != "yes" {
		t.Fatal("Apply discarded another controller's annotation")
	}
	bump()
	if err := app.ccg.MergeAnnotations(ctx, "abuseipdb", map[string]string{annotationCloudflareOK: "2026-11-20T00:00:00Z"}); err != nil {
		t.Fatalf("MergeAnnotations after a concurrent change: %v", err)
	}
	ccg.mu.Lock()
	defer ccg.mu.Unlock()
	ann := ccg.obj["metadata"].(map[string]any)["annotations"].(map[string]any)
	if ann[annotationCloudflareOK] != "2026-11-20T00:00:00Z" || ann["other.example/keep"] != "yes" {
		t.Fatalf("annotations after conflicting writes: %v", ann)
	}
	if ccg.requests["GET"] < 3 {
		t.Fatalf("expected re-reads after the conflicts, GETs=%d", ccg.requests["GET"])
	}
}

// The feed cap scales with ABUSEIPDB_LIMIT: an oversized response is rejected
// (once, without a retry) instead of being buffered up to the fixed 64 MiB.
func TestFetchRejectsBodyAboveTheScaledCap(t *testing.T) {
	var calls atomic.Int32
	big := strings.Repeat("198.51.100.7\n", (minResponseBytes/13)+1000) // just over 1 MiB
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		calls.Add(1)
		w.Header().Set("Content-Type", "text/plain")
		_, _ = w.Write([]byte(big))
	}))
	defer srv.Close()

	feed := &FeedClient{apiKey: "k", limit: 10000, http: srv.Client(), log: discardLogger(), endpoint: srv.URL, retryBase: time.Millisecond}
	if got := feed.maxBodyBytes(); got != minResponseBytes {
		t.Fatalf("cap for 10k entries = %d, want the %d floor", got, minResponseBytes)
	}
	_, _, err := feed.Fetch(context.Background())
	var tooLarge *responseTooLargeError
	if !errors.As(err, &tooLarge) || calls.Load() != 1 {
		t.Fatalf("want one call rejected as too large, got calls=%d err=%v", calls.Load(), err)
	}
	if got := (&FeedClient{limit: 500000}).maxBodyBytes(); got != 500000*maxBytesPerEntry {
		t.Fatalf("cap for 500k entries = %d", got)
	}
}

// A group above the API server's request limit fails with a clear error
// before any write is attempted.
func TestApplyRejectsOversizedGroupBeforeWriting(t *testing.T) {
	app, _, _ := syncScenario(t, 0)
	ccg := app.ccg
	huge := make([]netip.Prefix, 0, 200000)
	for i := range 200000 {
		huge = append(huge, netip.PrefixFrom(netip.AddrFrom4([4]byte{45, byte(i >> 16), byte(i >> 8), byte(i)}), 32))
	}
	_, err := ccg.Apply(context.Background(), "abuseipdb", huge, time.Now())
	if err == nil || !strings.Contains(err.Error(), "lower ABUSEIPDB_LIMIT") {
		t.Fatalf("want a size error, got %v", err)
	}
}

// A sync that found no group must not overwrite one created during its feed
// download: the shrink guard never saw that list.
func TestSyncDoesNotOverwriteConcurrentlyCreatedGroup(t *testing.T) {
	app, ccg, feedCalls := shrinkScenario(t, time.Minute)
	ctx := context.Background()
	created := ccg.obj
	ccg.obj = nil
	app.lastSuccess = time.Time{}
	feed := app.feed.http.Transport
	app.feed.http.Transport = roundTripFunc(func(r *http.Request) (*http.Response, error) {
		ccg.mu.Lock()
		ccg.obj = created
		ccg.mu.Unlock()
		if feed == nil {
			feed = http.DefaultTransport
		}
		return feed.RoundTrip(r)
	})

	if err := app.syncOnce(ctx); !errors.Is(err, errCIDRGroupChanged) {
		t.Fatalf("want rejection of a list computed against a missing group, got %v", err)
	}
	if got := ccg.entries(t); got != 200 || feedCalls.Load() != 1 {
		t.Fatalf("created group has %d entries (feed calls %d), want its 200", got, feedCalls.Load())
	}
	if app.lastSuccess.IsZero() {
		t.Fatal("the other writer's last success was not recovered")
	}
}

func TestStaleCloudflareClearRechecksPersistedFreshness(t *testing.T) {
	app, flaky, _ := syncScenario(t, 0)
	app.cfg.StaleBehavior = staleBehaviorFailOpen
	ctx := context.Background()
	cf := &statefulCloudflare{items: []string{"198.51.100.7"}}
	srv := httptest.NewServer(cf)
	defer srv.Close()
	app.cf = testCloudflareClient(t, srv, 0)
	app.groupStateKnown = true
	app.cfLastSuccess = time.Now().Add(-25 * time.Hour)

	// Unverifiable age: keep the list and back off.
	flaky.n.Store(1)
	app.staleTick(ctx)
	if n, _ := cf.state(); n != 1 || app.staleCFCleared || app.cfClearRetry.failures != 1 {
		t.Fatalf("list cleared without verifying its age: items=%d cleared=%v", n, app.staleCFCleared)
	}
	app.cfClearRetry.reset()

	// Another writer refreshed the list.
	other := &CIDRGroupClient{client: app.ccg.client, log: app.log}
	persist := func(ts time.Time) {
		t.Helper()
		if err := other.MergeAnnotations(ctx, "abuseipdb", map[string]string{annotationCloudflareOK: ts.UTC().Format(time.RFC3339)}); err != nil {
			t.Fatal(err)
		}
	}
	persist(time.Now())
	app.staleTick(ctx)
	if n, _ := cf.state(); n != 1 || app.staleCFCleared {
		t.Fatalf("cleared a list another writer refreshed: items=%d", n)
	}
	if age := time.Since(app.cfLastSuccess); age > time.Minute {
		t.Fatalf("persisted freshness not recovered (age %s)", age)
	}

	// Verified stale: clear.
	persist(time.Now().Add(-25 * time.Hour))
	app.cfLastSuccess = time.Now().Add(-26 * time.Hour)
	app.staleTick(ctx)
	if n, _ := cf.state(); n != 0 || !app.staleCFCleared {
		t.Fatalf("stale list kept: items=%d", n)
	}
}
