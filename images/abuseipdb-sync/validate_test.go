package main

import (
	"bytes"
	"context"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/rest"
)

func mustPrefix(t *testing.T, s string) netip.Prefix {
	t.Helper()
	p, err := netip.ParsePrefix(s)
	if err != nil {
		t.Fatalf("bad test prefix %q: %v", s, err)
	}
	return p
}

func TestParseBlacklistValid(t *testing.T) {
	body := []byte("1.2.3.4\n2001:db8::1\n\n# comment\n10.0.0.0/24\n::ffff:192.0.2.9\n")
	got, invalid, err := ParseBlacklist(body)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if invalid != 0 {
		t.Fatalf("unexpected invalid count: %d", invalid)
	}
	want := []string{"1.2.3.4/32", "10.0.0.0/24", "192.0.2.9/32", "2001:db8::1/128"}
	got = SortDedup(got)
	if len(got) != len(want) {
		t.Fatalf("want %d prefixes, got %d: %v", len(want), len(got), got)
	}
	for i := range want {
		if got[i].String() != want[i] {
			t.Fatalf("prefix %d: want %s, got %s", i, want[i], got[i])
		}
	}
}

func TestParseBlacklistRejectsBroadPrefixes(t *testing.T) {
	for _, broad := range []string{"8.0.0.0/7", "1.0.0.0/8", "104.16.0.0/12", "198.51.100.0/23", "2400::/6", "2001:db8::/47"} {
		_, invalid, err := ParseBlacklist([]byte("198.51.100.7\n" + broad + "\n"))
		if err == nil || invalid != 1 {
			t.Fatalf("%s: want the feed rejected with 1 invalid line, got invalid=%d err=%v", broad, invalid, err)
		}
	}
	// The floor itself is accepted.
	got, _, err := ParseBlacklist([]byte("198.51.100.0/24\n2001:db8::/48\n"))
	if err != nil || len(got) != 2 {
		t.Fatalf("/24 and /48 must be accepted: %v %v", got, err)
	}
}

func TestParseBlacklistRejectsMalformed(t *testing.T) {
	body := []byte("1.2.3.4\n<HTML>oops</HTML>\n5.6.7.8\n")
	_, invalid, err := ParseBlacklist(body)
	if err == nil {
		t.Fatal("expected error for malformed line")
	}
	if invalid != 1 {
		t.Fatalf("want 1 invalid line, got %d", invalid)
	}
}

func TestCanonicalPrefixMasking(t *testing.T) {
	got := canonicalPrefix(mustPrefix(t, "10.1.2.3/8"))
	if got.String() != "10.0.0.0/8" {
		t.Fatalf("want 10.0.0.0/8, got %s", got)
	}
}

func TestCanonicalPrefixMappedRange(t *testing.T) {
	// The IPv4-mapped /96 block must stay IPv6. Unmapping it to 0.0.0.0/0 would
	// make it overlap (and filter out) every IPv4 feed entry.
	got := canonicalPrefix(mustPrefix(t, "::ffff:0:0/96"))
	if got.String() == "0.0.0.0/0" {
		t.Fatal("mapped range must not collapse to 0.0.0.0/0")
	}
	if !got.Addr().Is4In6() || got.Bits() != 96 || got.Addr().Is4() {
		t.Fatalf("want the IPv6 mapped /96 block to stay IPv6, got %s", got)
	}
	// A mapped address is still unmapped to plain IPv4.
	if got := canonicalPrefix(mustPrefix(t, "::ffff:192.0.2.9/128")); got.String() != "192.0.2.9/32" {
		t.Fatalf("want 192.0.2.9/32, got %s", got)
	}
	// Sub-ranges of the mapped block are unmapped with adjusted bits.
	if got := canonicalPrefix(mustPrefix(t, "::ffff:192.0.2.0/120")); got.String() != "192.0.2.0/24" {
		t.Fatalf("want 192.0.2.0/24, got %s", got)
	}
}

func TestDefaultProtectedDoesNotFilterPublicIPv4(t *testing.T) {
	protected, err := ParseFilterList([]byte(strings.Join(defaultProtectedCIDRs, "\n")))
	if err != nil {
		t.Fatalf("parsing built-in protected CIDRs: %v", err)
	}
	feed := []netip.Prefix{
		mustPrefix(t, "8.8.8.8/32"),
		mustPrefix(t, "203.0.113.7/32"), // TEST-NET-3 is deliberately protected
		mustPrefix(t, "198.51.100.9/32"),
		mustPrefix(t, "192.0.2.1/32"),
		mustPrefix(t, "1.1.1.1/32"),
	}
	kept, removed := FilterOverlaps(feed, protected)
	if removed != 3 {
		t.Fatalf("want 3 removed (documentation ranges), got %d (kept=%v)", removed, kept)
	}
	for _, p := range kept {
		switch p.String() {
		case "8.8.8.8/32", "1.1.1.1/32":
		default:
			t.Fatalf("unexpected kept prefix %s", p)
		}
	}
}

func TestParseFilterListAllowsComments(t *testing.T) {
	data := []byte(`
# trusted office
203.0.113.10/32  # scanner
2001:db8:abcd::/48
`)
	got, err := ParseFilterList(data)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if len(got) != 2 {
		t.Fatalf("want 2 prefixes, got %d: %v", len(got), got)
	}
}

func TestFilterOverlapsException(t *testing.T) {
	entries := []netip.Prefix{
		mustPrefix(t, "203.0.113.10/32"),
		mustPrefix(t, "203.0.113.0/24"),
		mustPrefix(t, "198.51.100.20/32"),
	}
	exceptions := []netip.Prefix{mustPrefix(t, "203.0.113.10/32")}

	kept, removed := FilterOverlaps(entries, exceptions)
	if removed != 2 {
		t.Fatalf("want 2 removed (exact + containing /24), got %d", removed)
	}
	if len(kept) != 1 || kept[0].String() != "198.51.100.20/32" {
		t.Fatalf("unexpected kept list: %v", kept)
	}
}

func TestFilterOverlapsProtectedRange(t *testing.T) {
	entries := []netip.Prefix{
		mustPrefix(t, "10.42.0.5/32"),
		mustPrefix(t, "10.0.0.0/8"),
		mustPrefix(t, "8.8.8.8/32"),
	}
	protected := []netip.Prefix{mustPrefix(t, "10.42.0.0/16")}

	kept, removed := FilterOverlaps(entries, protected)
	if removed != 2 {
		t.Fatalf("want 2 removed, got %d", removed)
	}
	if len(kept) != 1 || kept[0].String() != "8.8.8.8/32" {
		t.Fatalf("unexpected kept list: %v", kept)
	}
}

func TestShrinkGuard(t *testing.T) {
	cases := []struct {
		previous, next, percent int
		want                    bool
	}{
		{0, 0, 50, false},
		{1000, 900, 50, false},
		{1000, 400, 50, true},
		{1000, 500, 50, false},
		{99, 1, 50, false},
		{1000, 1, 0, false},
	}
	for _, c := range cases {
		if got := shrinkRejected(c.previous, c.next, c.percent); got != c.want {
			t.Errorf("shrinkRejected(%d,%d,%d) = %v, want %v", c.previous, c.next, c.percent, got, c.want)
		}
	}
}

func TestSortDedupOrderAndInput(t *testing.T) {
	in := []netip.Prefix{
		mustPrefix(t, "2001:db8::1/128"),
		mustPrefix(t, "10.0.0.0/16"),
		mustPrefix(t, "9.9.9.9/32"),
		mustPrefix(t, "10.0.0.0/8"),
		mustPrefix(t, "100.0.0.1/32"),
		mustPrefix(t, "9.9.9.9/32"), // duplicate, not adjacent in the input
		mustPrefix(t, "2001:db8::/32"),
	}
	original := slices.Clone(in)
	got := SortDedup(in)
	// Numeric, not lexical: 9.x sorts before 10.x and 100.x; IPv4 before IPv6;
	// equal addresses by prefix length.
	want := []string{"9.9.9.9/32", "10.0.0.0/8", "10.0.0.0/16", "100.0.0.1/32", "2001:db8::/32", "2001:db8::1/128"}
	if len(got) != len(want) {
		t.Fatalf("want %d prefixes, got %d: %v", len(want), len(got), got)
	}
	for i := range want {
		if got[i].String() != want[i] {
			t.Fatalf("prefix %d: want %s, got %s (all: %v)", i, want[i], got[i], got)
		}
	}
	if !slices.Equal(in, original) {
		t.Fatalf("SortDedup modified its input: %v", in)
	}
	if out := SortDedup(nil); len(out) != 0 {
		t.Fatalf("SortDedup(nil) = %v, want empty", out)
	}
}

func BenchmarkSortDedup10k(b *testing.B) {
	in := make([]netip.Prefix, 0, 10000)
	for i := range 10000 {
		// Spread over the address space in a non-sorted order, with some duplicates.
		v := uint32(i*2654435761) | 1
		if i%50 == 0 {
			v = 1
		}
		a := netip.AddrFrom4([4]byte{byte(v >> 24), byte(v >> 16), byte(v >> 8), byte(v)})
		in = append(in, netip.PrefixFrom(a, 32))
	}
	b.ReportAllocs()
	for b.Loop() {
		SortDedup(in)
	}
}

func TestSortDedupDeterministic(t *testing.T) {
	a := SortDedup([]netip.Prefix{mustPrefix(t, "9.9.9.9/32"), mustPrefix(t, "1.1.1.1/32"), mustPrefix(t, "1.1.1.1/32")})
	b := SortDedup([]netip.Prefix{mustPrefix(t, "1.1.1.1/32"), mustPrefix(t, "9.9.9.9/32")})
	if len(a) != 2 || len(b) != 2 {
		t.Fatalf("dedup failed: %v %v", a, b)
	}
	for i := range a {
		if a[i] != b[i] {
			t.Fatalf("order differs: %v vs %v", a, b)
		}
	}
}

func TestDefaultProtectedNumericAddresses(t *testing.T) {
	cfg, err := ParseFilterList([]byte("10.0.0.0/8\nfc00::/7\n100.64.0.0/10"))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if len(cfg) != 3 {
		t.Fatalf("want 3 prefixes, got %d", len(cfg))
	}
}

func TestErrorReason(t *testing.T) {
	if got := errorReason(&rateLimitError{retryAfter: time.Minute}); got != "rate_limited" {
		t.Fatalf("want rate_limited, got %s", got)
	}
	if got := errorReason(&httpStatusError{status: 500}); got != "http" {
		t.Fatalf("want http, got %s", got)
	}
	if got := errorReason(context.Canceled); got != "canceled" {
		t.Fatalf("want canceled, got %s", got)
	}
}

func TestReadBoundedRejectsTruncation(t *testing.T) {
	data, err := readBounded(bytes.NewReader([]byte("198.51.100.12")), 13)
	if err != nil || string(data) != "198.51.100.12" {
		t.Fatalf("exact-limit read failed: data=%q err=%v", data, err)
	}
	if _, err := readBounded(bytes.NewReader([]byte("198.51.100.123")), 13); err == nil {
		t.Fatal("expected error when stream exceeds maxBytes")
	}
}

func TestInitialSyncDelay(t *testing.T) {
	now := time.Date(2026, 11, 12, 12, 0, 0, 0, time.UTC)
	interval := 6 * time.Hour
	sample := []netip.Prefix{mustPrefix(t, "8.8.8.8/32")}

	if got := initialSyncDelay(now, nil, interval, 1, false); got != 0 {
		t.Fatalf("nil state: want 0, got %s", got)
	}
	if got := initialSyncDelay(now, &GroupState{Exists: false}, interval, 1, false); got != 0 {
		t.Fatalf("missing group: want 0, got %s", got)
	}
	if got := initialSyncDelay(now, &GroupState{Exists: true, Prefixes: sample}, interval, 1, false); got != 0 {
		t.Fatalf("zero LastSuccess: want 0, got %s", got)
	}
	// Empty/cleared group below MinEntries -> sync immediately even if LastSuccess is recent.
	empty := &GroupState{Exists: true, LastSuccess: now.Add(-1 * time.Hour)}
	if got := initialSyncDelay(now, empty, interval, 1, false); got != 0 {
		t.Fatalf("empty group below minEntries: want 0, got %s", got)
	}
	// Fresh Cilium sync 2h ago -> wait 4h.
	state := &GroupState{Exists: true, Prefixes: sample, LastSuccess: now.Add(-2 * time.Hour), CloudflareLastSuccess: now.Add(-2 * time.Hour)}
	if got := initialSyncDelay(now, state, interval, 1, true); got != 4*time.Hour {
		t.Fatalf("fresh state: want 4h, got %s", got)
	}
	// Cloudflare newly enabled without prior Cloudflare push -> sync immediately.
	noCF := &GroupState{Exists: true, Prefixes: sample, LastSuccess: now.Add(-2 * time.Hour)}
	if got := initialSyncDelay(now, noCF, interval, 1, true); got != 0 {
		t.Fatalf("newly enabled Cloudflare: want 0, got %s", got)
	}
	// Expired sync 7h ago -> sync immediately.
	old := &GroupState{Exists: true, Prefixes: sample, LastSuccess: now.Add(-7 * time.Hour)}
	if got := initialSyncDelay(now, old, interval, 1, false); got != 0 {
		t.Fatalf("expired state: want 0, got %s", got)
	}
	// Clock skew (future LastSuccess) -> clamp to full interval.
	future := &GroupState{Exists: true, Prefixes: sample, LastSuccess: now.Add(5 * time.Minute)}
	if got := initialSyncDelay(now, future, interval, 1, false); got != interval {
		t.Fatalf("future state: want %s, got %s", interval, got)
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestSyncOnceRecordsBoundedDownloadErrorReason(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Retry-After", "60")
		w.WriteHeader(http.StatusTooManyRequests)
	}))
	defer srv.Close()

	// syncOnce reads the CIDR group before the feed; serve an absent group.
	kube := httptest.NewServer(&fakeCCGServer{})
	defer kube.Close()
	dyn, err := dynamic.NewForConfig(&rest.Config{Host: kube.URL})
	if err != nil {
		t.Fatalf("dynamic client: %v", err)
	}

	dir := t.TempDir()
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	client := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			clone := req.Clone(req.Context())
			u, _ := http.NewRequest(req.Method, srv.URL+req.URL.RequestURI(), nil)
			clone.URL = u.URL
			clone.Host = u.Host
			return srv.Client().Transport.RoundTrip(clone)
		}),
	}
	app := &App{
		cfg: &Config{
			CIDRGroupName:  "abuseipdb",
			ExceptionsFile: filepath.Join(dir, "exceptions.txt"),
			ProtectedFile:  filepath.Join(dir, "protected.txt"),
			MaxStaleAge:    24 * time.Hour,
		},
		log:  logger,
		feed: &FeedClient{apiKey: "test", limit: 100, http: client, log: logger},
		ccg:  &CIDRGroupClient{client: dyn, log: logger},
	}

	before := counterValue(t, metricSyncErrors.WithLabelValues("rate_limited"))
	if err := app.syncOnce(context.Background()); err == nil {
		t.Fatal("expected syncOnce error on HTTP 429")
	}
	after := counterValue(t, metricSyncErrors.WithLabelValues("rate_limited"))
	if after-before != 1 {
		t.Fatalf("metricSyncErrors{reason=rate_limited} delta = %v, want 1", after-before)
	}
}
