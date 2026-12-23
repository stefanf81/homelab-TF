package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"time"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"
)

const (
	managedByLabel         = "app.kubernetes.io/managed-by"
	managedByName          = "abuseipdb-sync"
	annotationLastOK       = "abuseipdb.io/last-success"
	annotationCloudflareOK = "abuseipdb.io/cloudflare-last-success"
	annotationCount        = "abuseipdb.io/entries"
	annotationStale        = "abuseipdb.io/stale-cleared-at"
)

// CiliumCIDRGroup graduated to v2 in Cilium 1.20; v2alpha1 is deprecated.
var ccgGVR = schema.GroupVersionResource{
	Group:    "cilium.io",
	Version:  "v2",
	Resource: "ciliumcidrgroups",
}

var errCIDRGroupChanged = errors.New("CiliumCIDRGroup changed since the synchronization read it")

type CIDRGroupClient struct {
	client dynamic.Interface
	log    *slog.Logger
	// retryBase is the first GetWithRetry backoff (1s when zero).
	retryBase time.Duration

	// last is the most recent copy of the group this client read or wrote
	// (~190 KiB at 10k entries). Apply and MergeAnnotations start from it instead
	// of fetching the object again; the resourceVersion makes the API server
	// reject a write based on a stale copy (409), after which they re-read.
	// lastName is the group last describes; with a nil last, that group was
	// read and did not exist. Empty: nothing has been read yet.
	mu       sync.Mutex
	last     *unstructured.Unstructured
	lastName string
}

func (c *CIDRGroupClient) remember(name string, obj *unstructured.Unstructured) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.last, c.lastName = obj, name
}

// cached returns the remembered copy of the named group and whether there is
// one. (nil, true) means the last read found no such group.
func (c *CIDRGroupClient) cached(name string) (*unstructured.Unstructured, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.lastName != name {
		return nil, false
	}
	return c.last, true
}

// fetch reads the group from the API server (nil, nil when it does not exist).
func (c *CIDRGroupClient) fetch(ctx context.Context, name string) (*unstructured.Unstructured, error) {
	obj, err := c.client.Resource(ccgGVR).Get(ctx, name, metav1.GetOptions{})
	if apierrors.IsNotFound(err) {
		c.remember(name, nil)
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	c.remember(name, obj)
	return obj, nil
}

// cidrGroupGetAttempts bounds GetWithRetry.
const cidrGroupGetAttempts = 3

// maxCIDRGroupBytes is the API server's default request body limit (3 MiB).
// The group is one object (~19 bytes per entry, ~190 KiB at 10k), so a much
// larger ABUSEIPDB_LIMIT fails here with a clear error instead of an opaque
// apiserver/datastore rejection. etcd-backed clusters reject objects above
// ~1.5 MiB (about 78k entries) earlier; this cluster's k3s uses SQLite.
const maxCIDRGroupBytes = 3 << 20

type GroupState struct {
	Exists                bool
	Prefixes              []netip.Prefix
	LastSuccess           time.Time
	CloudflareLastSuccess time.Time
	ManagedByUs           bool
}

type ApplyResult struct {
	Changed bool
	Added   int
	Removed int
	Created bool
	Skipped bool // stale clear no longer eligible
}

// buildRestConfig prefers in-cluster credentials and falls back to a
// kubeconfig for local development and tests.
func buildRestConfig() (*rest.Config, error) {
	if cfg, err := rest.InClusterConfig(); err == nil {
		return cfg, nil
	}
	if kc := os.Getenv("KUBECONFIG"); kc != "" {
		return clientcmd.BuildConfigFromFlags("", kc)
	}
	if home, err := os.UserHomeDir(); err == nil {
		return clientcmd.BuildConfigFromFlags("", filepath.Join(home, ".kube", "config"))
	}
	return nil, errors.New("no in-cluster configuration and no kubeconfig found")
}

// GetWithRetry is Get with a short in-process retry (3 attempts, 1s then 2s)
// for transient apiserver errors. It runs before every feed download and at
// startup, where a failed read used to cost a daily AbuseIPDB call or skip the
// quota-saving startup delay.
func (c *CIDRGroupClient) GetWithRetry(ctx context.Context, name string) (*GroupState, error) {
	wait := c.retryBase
	if wait <= 0 {
		wait = time.Second
	}
	for attempt := 1; ; attempt++ {
		state, err := c.Get(ctx, name)
		if err == nil || attempt == cidrGroupGetAttempts {
			return state, err
		}
		c.log.Warn("cannot read CiliumCIDRGroup, retrying", "attempt", attempt, "wait", wait.String(), "error", err)
		select {
		case <-time.After(wait):
		case <-ctx.Done():
			return nil, ctx.Err()
		}
		wait *= 2
	}
}

func (c *CIDRGroupClient) Get(ctx context.Context, name string) (*GroupState, error) {
	obj, err := c.fetch(ctx, name)
	if err != nil {
		return nil, fmt.Errorf("getting CiliumCIDRGroup %q: %w", name, err)
	}
	if obj == nil {
		return &GroupState{}, nil
	}
	prefixes, err := parseExternalCIDRs(obj)
	if err != nil {
		return nil, fmt.Errorf("parsing existing CiliumCIDRGroup %q: %w", name, err)
	}
	state := &GroupState{
		Exists:      true,
		Prefixes:    prefixes,
		ManagedByUs: isManagedByUs(obj),
	}
	state.LastSuccess = annotatedTime(obj, annotationLastOK)
	state.CloudflareLastSuccess = annotatedTime(obj, annotationCloudflareOK)
	return state, nil
}

// Apply writes the desired prefix list to the CIDR group in place, never
// deleting and recreating it. A zero successTime preserves the existing
// last-success annotation during startup filter pruning.
func (c *CIDRGroupClient) Apply(ctx context.Context, name string, prefixes []netip.Prefix, successTime time.Time) (ApplyResult, error) {
	return c.apply(ctx, name, prefixes, successTime, time.Time{})
}

// ClearStale checks the cutoff on every resourceVersion, including after a
// conflict: a clear based on an older snapshot cannot erase a refresh.
func (c *CIDRGroupClient) ClearStale(ctx context.Context, name string, clearBefore time.Time) (ApplyResult, error) {
	return c.apply(ctx, name, nil, time.Time{}, clearBefore)
}

func (c *CIDRGroupClient) apply(
	ctx context.Context,
	name string,
	prefixes []netip.Prefix,
	successTime time.Time,
	clearBefore time.Time,
) (ApplyResult, error) {
	desired := prefixesToStrings(prefixes)
	var original *unstructured.Unstructured
	var originalPrefixes []netip.Prefix

	for attempt := 1; attempt <= 5; attempt++ {
		// First attempt: the copy read moments ago by the same sync (syncOnce reads
		// the group before the feed download). A group that read found missing
		// stays missing here, so one created since fails the Create below instead
		// of passing for the snapshot. Later attempts re-read.
		obj, known := c.cached(name)
		if !known || attempt > 1 {
			var err error
			if obj, err = c.fetch(ctx, name); err != nil {
				return ApplyResult{}, fmt.Errorf("getting CiliumCIDRGroup %q: %w", name, err)
			}
		}

		clearing := !clearBefore.IsZero()
		if clearing {
			if obj == nil {
				return ApplyResult{Skipped: true}, nil
			}
			last := annotatedTime(obj, annotationLastOK)
			if last.IsZero() || !last.Before(clearBefore) {
				return ApplyResult{Skipped: true}, nil
			}
		}

		if attempt == 1 {
			original = obj
		} else if !clearing && (original == nil) != (obj == nil) {
			return ApplyResult{}, errCIDRGroupChanged
		}

		if obj == nil {
			created := newCIDRGroup(name)
			if err := setGroupList(created, desired, successTime, false); err != nil {
				return ApplyResult{}, err
			}
			if err := checkObjectSize(created); err != nil {
				return ApplyResult{}, err
			}
			result, err := c.client.Resource(ccgGVR).Create(ctx, created, metav1.CreateOptions{})
			if err != nil {
				if apierrors.IsAlreadyExists(err) || apierrors.IsConflict(err) {
					continue
				}
				return ApplyResult{}, fmt.Errorf("creating CiliumCIDRGroup %q: %w", name, err)
			}
			c.remember(name, result)
			c.log.Info("created CiliumCIDRGroup", "name", name, "entries", len(desired))
			return ApplyResult{Changed: len(desired) > 0, Added: len(desired), Created: true}, nil
		}

		if !isManagedByUs(obj) {
			return ApplyResult{}, fmt.Errorf(
				"CiliumCIDRGroup %q exists but is not managed by %s; refusing to overwrite it",
				name, managedByName)
		}

		current, err := parseExternalCIDRs(obj)
		if err != nil {
			return ApplyResult{}, fmt.Errorf("parsing existing CiliumCIDRGroup %q: %w", name, err)
		}
		if attempt == 1 {
			originalPrefixes = current
		} else if !clearing && (obj.GetUID() != original.GetUID() ||
			!slices.Equal(current, originalPrefixes) ||
			obj.GetAnnotations()[annotationLastOK] != original.GetAnnotations()[annotationLastOK]) {
			// A normal sync or startup prune computed its list from the first
			// snapshot. A metadata-only conflict is safe to retry; a change to
			// the list or its freshness needs a new synchronization decision.
			return ApplyResult{}, errCIDRGroupChanged
		}
		added, removed := diffPrefixes(current, prefixes)

		updated := obj.DeepCopy()
		if err := setGroupList(updated, desired, successTime, clearing); err != nil {
			return ApplyResult{}, err
		}
		if err := checkObjectSize(updated); err != nil {
			return ApplyResult{}, err
		}
		result, err := c.client.Resource(ccgGVR).Update(ctx, updated, metav1.UpdateOptions{})
		if err != nil {
			if apierrors.IsConflict(err) || apierrors.IsNotFound(err) {
				c.log.Info("CiliumCIDRGroup update conflict, retrying", "name", name, "attempt", attempt)
				select {
				case <-time.After(time.Duration(attempt) * 250 * time.Millisecond):
				case <-ctx.Done():
					return ApplyResult{}, ctx.Err()
				}
				continue
			}
			return ApplyResult{}, fmt.Errorf("updating CiliumCIDRGroup %q: %w", name, err)
		}
		c.remember(name, result)
		return ApplyResult{Changed: added > 0 || removed > 0, Added: added, Removed: removed}, nil
	}
	return ApplyResult{}, fmt.Errorf("updating CiliumCIDRGroup %q: too many resourceVersion conflicts", name)
}

func checkObjectSize(obj *unstructured.Unstructured) error {
	b, err := obj.MarshalJSON()
	if err != nil {
		return err
	}
	if len(b) > maxCIDRGroupBytes {
		return fmt.Errorf("CiliumCIDRGroup %q would be %d bytes, above the API server's %d-byte request limit; lower ABUSEIPDB_LIMIT",
			obj.GetName(), len(b), maxCIDRGroupBytes)
	}
	return nil
}

func newCIDRGroup(name string) *unstructured.Unstructured {
	return &unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": "cilium.io/v2",
		"kind":       "CiliumCIDRGroup",
		"metadata": map[string]interface{}{
			"name": name,
			"labels": map[string]interface{}{
				"app.kubernetes.io/name":       "abuseipdb-sync",
				"app.kubernetes.io/component":  "ip-reputation-feed",
				"app.kubernetes.io/part-of":    "infrastructure",
				"app.kubernetes.io/managed-by": managedByName,
				"security-source":              "abuseipdb",
			},
		},
	}}
}

func setGroupList(obj *unstructured.Unstructured, desired []string, successTime time.Time, clear bool) error {
	cidrs := make([]any, 0, len(desired))
	for _, prefix := range desired {
		cidrs = append(cidrs, prefix)
	}
	if err := unstructured.SetNestedSlice(obj.Object, cidrs, "spec", "externalCIDRs"); err != nil {
		return err
	}

	ann := obj.GetAnnotations()
	if ann == nil {
		ann = map[string]string{}
	}
	ann[annotationCount] = fmt.Sprintf("%d", len(desired))
	if !successTime.IsZero() {
		ann[annotationLastOK] = successTime.UTC().Format(time.RFC3339)
		delete(ann, annotationStale)
	}
	if clear {
		ann[annotationStale] = time.Now().UTC().Format(time.RFC3339)
	}
	obj.SetAnnotations(ann)
	return nil
}

func annotatedTime(obj *unstructured.Unstructured, key string) time.Time {
	ts, _ := time.Parse(time.RFC3339, obj.GetAnnotations()[key])
	return ts
}

// MergeAnnotations sets the given annotations on the managed CIDR group,
// preserving all other annotations. It is used to persist per-sink success
// timestamps outside of the list update path.
//
// The write is a JSON merge patch of just the annotations, carrying the
// resourceVersion of the copy whose ownership was checked, so it fails with a
// conflict (and is retried on a fresh read) if the group changed in between. It
// used to re-read and re-send the whole ~190 KiB object for one timestamp.
func (c *CIDRGroupClient) MergeAnnotations(ctx context.Context, name string, annotations map[string]string) error {
	for attempt := 1; attempt <= 5; attempt++ {
		obj, _ := c.cached(name)
		if obj == nil || attempt > 1 {
			var err error
			if obj, err = c.fetch(ctx, name); err != nil {
				return fmt.Errorf("getting CiliumCIDRGroup %q: %w", name, err)
			}
			if obj == nil {
				return nil
			}
		}
		if !isManagedByUs(obj) {
			return fmt.Errorf("CiliumCIDRGroup %q is not managed by %s", name, managedByName)
		}
		ann := obj.GetAnnotations()
		if ann == nil {
			ann = map[string]string{}
		}
		changed := false
		for k, v := range annotations {
			if ann[k] != v {
				ann[k] = v
				changed = true
			}
		}
		if !changed {
			return nil
		}
		patch, err := json.Marshal(map[string]any{"metadata": map[string]any{
			"resourceVersion": obj.GetResourceVersion(),
			"annotations":     annotations,
		}})
		if err != nil {
			return err
		}
		result, err := c.client.Resource(ccgGVR).Patch(ctx, name, types.MergePatchType, patch, metav1.PatchOptions{})
		if err != nil {
			if apierrors.IsConflict(err) || apierrors.IsNotFound(err) {
				continue
			}
			return fmt.Errorf("updating annotations on CiliumCIDRGroup %q: %w", name, err)
		}
		c.remember(name, result)
		return nil
	}
	return fmt.Errorf("updating annotations on CiliumCIDRGroup %q: too many resourceVersion conflicts", name)
}

func parseExternalCIDRs(obj *unstructured.Unstructured) ([]netip.Prefix, error) {
	raw, found, err := unstructured.NestedStringSlice(obj.Object, "spec", "externalCIDRs")
	if err != nil {
		return nil, err
	}
	if !found {
		return nil, nil
	}
	out := make([]netip.Prefix, 0, len(raw))
	for _, s := range raw {
		p, err := parseEntry(s)
		if err != nil {
			return nil, err
		}
		out = append(out, p)
	}
	return out, nil
}

func isManagedByUs(obj *unstructured.Unstructured) bool {
	return obj.GetLabels()[managedByLabel] == managedByName
}

func diffPrefixes(current, desired []netip.Prefix) (added, removed int) {
	cur := make(map[netip.Prefix]struct{}, len(current))
	for _, p := range current {
		cur[p] = struct{}{}
	}
	des := make(map[netip.Prefix]struct{}, len(desired))
	for _, p := range desired {
		des[p] = struct{}{}
	}
	for p := range des {
		if _, ok := cur[p]; !ok {
			added++
		}
	}
	for p := range cur {
		if _, ok := des[p]; !ok {
			removed++
		}
	}
	return added, removed
}
