# Custom Grafana dashboards (app layer)

Provisioning model:

- `kustomization.yaml` generates one ConfigMap per dashboard from the JSON file
  next to it (`configMapGenerator`, `disableNameSuffixHash: true`).
- The Grafana sidecar discovers ConfigMaps labeled `grafana_dashboard: "1"` in
  the `monitoring` namespace and reloads Grafana after changes
  (`sidecar.dashboards` in `gitops/monitoring/platform/release.yaml`).
- The `grafana_folder` annotation places each dashboard in a Grafana folder
  (sidecar `folderAnnotation` + `provider.foldersFromFilesStructure`).
- ConfigMap names and dashboard UIDs are stable on purpose: the sidecar adopts
  the existing dashboard instead of creating a duplicate. Do not rename a
  ConfigMap or change a dashboard `uid` without a migration plan.
- Datasource references use template variables (`datasource` for
  VictoriaMetrics, `lokiDatasource` for Loki) so UIDs stay portable.
- Navigation tag, shared crosshair, annotations and drill-down links are
  described in `gitops/monitoring/logging/dashboards/SOURCE.md` ("Conventions
  shared by all dashboards"); they apply to the dashboards in this directory too.

| File | ConfigMap | Dashboard UID | Folder | Source |
|---|---|---|---|---|
| `abuseipdb-security.json` | `abuseipdb-security-dashboard` | `abuseipdb-security` | Security | In-repo original; see `docs/ABUSEIPDB_CILIUM_BLOCKLIST.md`. |
| `blocked-sources.json` | `blocked-sources-dashboard` | `blocked-sources` | Security | In-repo original; see below and `docs/ABUSEIPDB_CILIUM_BLOCKLIST.md`. |
| `taskflow-performance.json` | `taskflow-performance-dashboard` | `taskflow-performance` | Taskflow | In-repo original (backend JVM/HTTP/Hikari/PostgreSQL/Redis + pod/node/disk metrics). HTTP p95 needs the backend to publish histogram buckets; `gitops/apps/taskflow/backend.yaml` sets `MANAGEMENT_METRICS_DISTRIBUTION_PERCENTILESHISTOGRAM_HTTP_SERVER_REQUESTS=true` with a 5 ms to 10 s range (48 buckets per series). The panel's mean and max series work without it. Backend CPU is shown against its request (no CPU limit since PERF-02); requests and limits are deduplicated with `max by (namespace, pod, container)` across kube-state-metrics replacements. |
| `cert-manager.json` | `cert-manager-dashboard` | `cert-manager` | Platform | In-repo original (certificate expiry/readiness/renewal, ACME requests, controller sync errors). Metric names and labels checked against cert-manager v1.22.0 (`pkg/metrics`, `internal/collectors`). ACME latency is a summary metric (no histogram buckets), so the dashboard shows the mean per ACME action. A certificate that was never issued reports expiry 0; the expiry panels leave it out and the Not ready panels show it. |
| `kubernetes-system-api-server.json` | `kubernetes-system-api-server-dashboard` | `k8s_system_apisrv` | Platform | Vendored from the dashboard provisioned by VictoriaMetrics' sync job, originally [dotdc's API server dashboard](https://github.com/dotdc/grafana-dashboards-kubernetes/blob/2437f16eeef78e1cdd6599c751c4fc2364931239/dashboards/k8s-system-api-server.json) ([Apache-2.0](LICENSE.grafana-dashboards-kubernetes)). The upstream source is disabled in the stack release so it does not provision the same UID. The local copy uses the shared `homelab` navigation and crosshair, and refreshes once per minute. Both p99 panels use [recording rules](../apiserver-recording-rules.yaml) over the retained SLI histogram, which excludes webhook duration and API Priority and Fairness queue wait. The recorded p99 history starts at deployment. Units corrected: the mean latency panels are in seconds (upstream labels them ms) and CPU is a fraction of one core (`percentunit`; upstream shows it 100 times too low). |
| `kyverno.json` | `kyverno-dashboard` | `kyverno` | Security | In-repo original (policy results, admission requests/latency, controller health and resource use). Since 2026-10-22 the policies are CEL `ValidatingPolicy` objects, so the result panels read `kyverno_validating_policy_results_total` (labels `policy_name`, `policy_validation_mode`, `resource_kind`, `execution_cause`, `result`; no rule names) and latency reads `kyverno_validating_policy_execution_duration_seconds`; metric names and labels checked against Kyverno v1.20.0 (`pkg/metrics/vpol.go`; 1.20 removed the legacy `kyverno_policy_results`, `kyverno_policy_changes` and `kyverno_policy_rule_info` metrics, none of which the dashboard reads). Kyverno 1.20 exports no info, readiness or change metric for CEL policies, so *Active policies* counts the policies seen by the hourly background scan, *Blocked admissions* replaces the rule-readiness stat, and *Evaluations by policy* replaces the policy-change panel. The chart's default `metricsExposure` keys for the counters end in `_total` and never matched Kyverno's instrument names (no `_total`), so every label was exported; the HelmRelease now nulls those keys and sets the matching ones, dropping `resource_namespace` and `policy_namespace` from the policy-result counters and `resource_namespace` from admission requests (needs a controller restart). The controllers have no CPU limit; CPU is shown against the request. Requests and limits are taken `max by (namespace, pod, container)` before summing, so the brief overlap of two kube-state-metrics pods during a rollout does not halve the ratios. Policy Reporter's per-resource violations are not included: its metric names could not be verified offline. |
| `cilium-agent.json` | `cilium-agent-dashboard` | `cilium-agent` | Platform | Vendored from the Cilium v1.20.5 chart (file unchanged since v1.20.4), `install/kubernetes/cilium/files/cilium-agent/dashboards/cilium-dashboard.json` (upstream uid `vtuWtdumz`). Local changes: `${DS_PROMETHEUS}` replaced by the `datasource` variable, uid/title/tags/navigation link/crosshair/refresh set to the shared conventions; dead `kvstore` panels (CRD mode), disabled `cilium_bpf_syscall_duration_seconds_*` and removed `cilium_services_events_total` panels dropped; `[30s]`/`[1m]` rate windows replaced with `[$__rate_interval]`; endpoint regeneration quantiles aggregated with `sum by (le, scope)`; *CPU Usage per node* reduced to one `sum by (pod) (rate(...))` query (upstream ran min/avg/max `by (pod)` with `irate`, three identical series per agent); legends fixed on *Node Events* (`{{event_type}}`, upstream used the non-existent `eventType`) and *Policy Denies: L7* (`{{proxy_type}}`, the query has no `reason` label); *Endpoint regenerations* and *Controllers* multiply their per-second rate by 60 to match their per-minute unit, and the *Failed* controllers gauge is a plain count; the *API* and *Cilium* rows (59 of 66 panels) are collapsed so a dashboard open, refreshed every minute, only queries the overview and *Generic* rows until one is expanded. Every query filters on `k8s_app="cilium"`, which the `cilium-agent` VMServiceScrape adds through `targetLabels: [k8s-app]`. |
| `hubble.json` | `hubble-dashboard` | `hubble` | Platform | Vendored from the Cilium v1.20.5 chart (file unchanged since v1.20.4), `files/hubble/dashboards/hubble-dashboard.json` (upstream uid `5HftnJAWz`), migrated to `schemaVersion: 39` `timeseries` panels (defunct legacy `alert` blocks removed), `[1m]`/`[5m]` rate windows replaced with `[$__rate_interval]`, HTTP latency quantiles aggregated with `sum by (le, method)`. Dropped panels that require unconfigured high-cardinality labels or handlers (*Protocol Usage*, *Top 10 Port Distribution*, *HTTP responses*, *Top 10 Source/Destination Pods with Denied Packets*, *Pods with DNS errors*, *Top 10 DNS Queries per minute*). The *HTTP* and *DNS* rows (10 of 28 queries) are collapsed, so the one-minute refresh runs only the processing, network and policy panels until one is expanded. |

## Blocked Sources scope

Per-IP view of traffic rejected at the two enforcement layers:

- Cloudflare edge blocks come from the `firewallEventsAdaptive` collector in
  `abuseipdb-sync` (Loki `job=cloudflare-firewall`). Security Events API
  retention depends on the Cloudflare plan (see `docs/ABUSEIPDB_CILIUM_BLOCKLIST.md`)
  and only limits backfill; the panels read what was collected into Loki.
- Cilium drops come from the Hubble flow export shipped by Alloy (Loki
  `job=hubble-flows`). `reserved:ingress` has no BPF policy map, so the
  direct-to-origin denylist is enforced by the Gateway's Envoy and shows up only
  as `DROPPED` flows with no `drop_reason_desc`, source identity 8, the client
  address as source IP and the backend as destination. `POLICY_DENIED` flows
  involving identity 8 are datapath default-deny drops, typically the Gateway's
  connection to a backend, never the denylist. Reasonless flows cannot be
  attributed to a specific policy. The top source-IP table lists flows towards
  identity 8 plus reasonless flows from it, so Envoy-denied clients appear and
  the gateway's own address does not.
- Cloudflare numbers are lower bounds: `firewallEventsAdaptive` is adaptively
  sampled and the collector reads at most `CLOUDFLARE_FIREWALL_LIMIT` rows per
  window; the "Cloudflare capped windows" tile shows capped windows.

Per-IP values are parsed at query time; they are never Prometheus labels.

Block/drop volume uses neutral stat colours; collector freshness and errors retain
health thresholds. Sparse event charts use bars without connecting missing
intervals. Sampled user agents wrap with a capped row height and a cell inspector;
their counts still describe sampled groups, not an exact user-agent ranking.

Updating a dashboard:

1. Edit the JSON file (keep the `uid` and the datasource template variables).
2. Run the dashboard validation:
   `ruby tests/monitoring/validate-dashboards.rb gitops/monitoring/logging/dashboards/*.json gitops/monitoring/app/dashboards/*.json`
   (add `LOKI_URL=...` for LogQL parsing) or the full suite
   `images/taskflow-caddy-coraza/tests/validate-configs.sh`
   (requires docker, go, helm, ruby, python3 and kubectl). Without Docker, `go run .` in `tests/monitoring/query-parse` parses every query with the deployed LogQL and MetricsQL parsers (see `tests/README.md`). The suite also renders both
   Kustomizations with `kubectl kustomize` and fails if a JSON file is not
   provisioned by their `configMapGenerator`s, drifts from its rendered
   ConfigMap, lacks the `grafana_dashboard` label, or has no valid relative
   `grafana_folder` annotation. Run it after adding a dashboard file or
   editing a `kustomization.yaml`.
3. Commit; Flux applies the updated ConfigMap and the sidecar reloads Grafana.
4. After Flux has reconciled, check the live cluster:
   `python3 tests/monitoring/verify-dashboards-live.py --grafana --ranges all`
   (needs kubectl and `GRAFANA_TOKEN`, a Viewer service account token; opens temporary port-forwards). It runs every dashboard
   query against VMSingle and Loki with the default variables (ERROR fails,
   EMPTY is reported as "No data right now"), checks the label sources and
   counts the dashboards rely on, and confirms Grafana serves the repo JSON.
   `--ranges all` repeats the query sweep from 1h to 30d with Grafana's step:
   a query that passes at the 6h default can exceed VMSingle's per-query
   memory budget at 13-30 days (four such queries, three panels and a shared annotation, on
   2026-12-13), so run it after changing a query or a panel's interval.
   `--spoof-url https://<site>` additionally sends one request with a fake
   WAF `Messages` header and checks that it is not counted as a detection.

For dashboards imported from elsewhere, record the upstream URL/ID and the local
adaptations in this file.
