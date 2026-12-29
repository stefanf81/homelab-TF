# AbuseIPDB → Cilium + Cloudflare Ingress Denylist

> **Status: ACTIVE.** Both sinks are deployed and verified: 10,000 validated
> entries in each, Cloudflare edge blocking confirmed (403 with `cf-ray`), the
> Cilium `CiliumClusterwideNetworkPolicy` enabled (Stage 4), and per-IP block
> visibility live in Grafana (`Blocked Sources`).

Runtime-managed IP reputation blocking fed by the
[AbuseIPDB blacklist API](https://docs.abuseipdb.com/#blacklist-endpoint). One
synchronizer maintains two enforcement sinks from the same validated list:

* **Cilium** (`CiliumCIDRGroup` + `CiliumClusterwideNetworkPolicy`) for traffic
  that reaches the cluster directly (direct-to-origin, LAN).
* **Cloudflare** (account IP list + one zone WAF custom rule) for the proxied
  public hostnames, where Cloudflare sees the real client IP.

The feed is **not** stored in Caddy, Coraza or Git.

```text
                       AbuseIPDB blacklist
                              │
                              ▼
                     abuseipdb-sync (in-cluster)
                     validate → normalize → exceptions → dedupe/sort
                       │                              │
                       ▼                              ▼
          CiliumCIDRGroup/abuseipdb          Cloudflare IP list "abuseipdb"
                       │                              │
          CCNP deny on reserved:ingress      Zone WAF custom rule:
          (direct-to-origin / LAN)           ip.src in $abuseipdb → Block
                       │                              │
                       ▼                              ▼
                  Cilium Gateway ─────────────► Cloudflare edge
                                                       │
                                                       ▼
                                                Caddy → Coraza → app
```

Caddy + Coraza remain responsible for application-layer protections (SQLi, XSS,
LFI/RFI, RCE, OWASP CRS). The AbuseIPDB feed is an **IP reputation control**,
not a WAF replacement, and it is never duplicated into Caddy/Coraza.

## Components

| Component | Location | Notes |
|---|---|---|
| Synchronizer image | `images/abuseipdb-sync/` + `.github/workflows/build-abuseipdb-sync.yaml` | Go, distroless, public GHCR package `ghcr.io/stefanf81/abuseipdb-sync` (`0.3.5-r12`, signed and attested by `publish-image.yaml`, pinned by digest in `deployment.yaml`) |
| Controller manifests | `gitops/platform/abuseipdb/` | Deployment, SA, RBAC, config, secret, Service, network policies |
| Flux Kustomization | `gitops/clusters/taskflow/abuseipdb.yaml` | `dependsOn: infra-controllers`, SOPS decryption |
| Deny policy | `gitops/infrastructure/configs/cilium/abuseipdb-ingress-deny.yaml` | Active: `reserved:ingress` ingest deny via `cidrGroupRef` |
| Cloudflare edge sink | managed by the synchronizer via the Cloudflare API | IP list `abuseipdb` + zone rule `ref: abuseipdb` (action `block`) |
| Feed dashboard | `gitops/monitoring/app/dashboards/abuseipdb-security.json` | Grafana dashboard `AbuseIPDB Security` (sync/health) |
| Blocked-sources dashboard | `gitops/monitoring/app/dashboards/blocked-sources.json` | Grafana dashboard `Blocked Sources` (per-IP CF blocks + Cilium denials) |
| Cilium flow export | `gitops/infrastructure/controllers/cilium/release.yaml` (`hubble.export.static`) | DROPPED/ERROR flows → `/var/run/cilium/hubble/events.log` |
| Log shipping | `gitops/monitoring/logging/alloy-release.yaml` | Alloy ships the `abuseipdb` namespace and the Hubble flow file to Loki |

The dynamic `CiliumCIDRGroup/abuseipdb` is created and updated **only** by the
synchronizer. It is deliberately absent from Git and from every Flux inventory,
so `prune` can never delete it and no reconciliation can fight the controller.
The Cloudflare list and rule are likewise runtime-managed (the rule uses a
stable `ref` so only that rule is ever touched).

### What counts as a block

| Layer | Source | Notes |
|---|---|---|
| Cloudflare, our denylist | `firewallCustom` events | The AbuseIPDB IP-list rule (`ref: abuseipdb`). |
| Cloudflare, Cloudflare-owned rules | `firewallManaged` events | Cloudflare's Free Managed Ruleset also blocks scans/bots; shown separately. |
| Cilium datapath | none for this policy | `reserved:ingress` has no BPF policy map, so the CIDR deny never reaches the datapath. `POLICY_DENIED` (BPF default-deny) and `POLICY_DENY` (BPF deny rule) drops involving identity 8 come from other policies, typically a backend refusing the gateway's upstream connection; they are not AbuseIPDB blocks. |
| Cilium Envoy (L7) | flow logs with verdict `DROPPED` and **no** `drop_reason_desc` (source identity 8, the client address as source IP, the backend as destination); metric `hubble_drop_total{reason="DROP_REASON_UNKNOWN"}` | Envoy-enforced denials at `reserved:ingress`: the CIDR deny, shared with every other Envoy L4/L7 denial, so the export cannot tell the AbuseIPDB deny from other reasonless drops. |

## Source IP and enforcement split (Cloudflare proxy)

All five public hostnames are Cloudflare-proxied (`PROXIED=true` in
`gitops/apps/taskflow/cloudflare-ddns.yaml`; verified with DNS lookups returning
Cloudflare anycast addresses). The real path is:

```text
real client → Cloudflare edge → WAN port-forward → Cilium LB (192.168.50.201)
```

Consequences:

* **Cloudflare sees the real client IP.** The Cloudflare edge sink (IP list +
  `ip.src in $abuseipdb → Block` rule) is therefore the enforcement point that
  actually protects proxied Internet traffic. Blocked requests are rejected at
  the Cloudflare edge and never reach the origin at all.
* **Cilium/Envoy sees Cloudflare edge IPs** for proxied traffic, so the Cilium
  denylist can only match addresses that actually arrive at the Cilium LB:
  direct-to-origin traffic (e.g. scanners hitting the WAN address with a forged
  `Host: www.jokelab.dev` header) and LAN/future non-proxied listeners. This is
  why both sinks exist.
* Cilium L7 header matching cannot substitute for the edge sink: it does not
  support CIDR/regex and one rule per IP is explicitly out of scope.
* The real client IP remains visible downstream in `X-Forwarded-For` and is used
  by Caddy/Coraza and the Taskflow WAF dashboards. Caddy resolves `{client_ip}`
  from the right-to-left XFF walk, skipping the trusted Cloudflare ranges and the
  peer; `CF-Connecting-IP` is deliberately ignored because a direct-to-origin
  client can supply it. See `docs/CORAZA_CONFIGURATION.md` § "Client IP
  Forwarding" for the trusted-proxy details.

TLS terminates **at the Cilium Gateway** (`mode: Terminate`, cert
`taskflow-tls-secret` managed by cert-manager/Let's Encrypt HTTP-01). Caddy
receives plain HTTP from Envoy; Envoy appends the visible source address to
`X-Forwarded-For` and passes `CF-Connecting-IP` through (unused by the WAFs).

## Synchronizer behavior

Pipeline per cycle:

```text
GET /api/v2/blacklist?plaintext=true&limit=…   (Accept: text/plain)
  → strict validation (any malformed line, or a range broader than /24 for
    IPv4 or /48 for IPv6, aborts the whole update)
  → canonicalize IP→/32,/128 and mask CIDRs
  → drop internal/reserved ranges (built-in + protected-cidrs.txt, which also
    carries Cloudflare's edge ranges)
  → subtract trusted exceptions (exceptions.txt)
  → deduplicate + deterministic sort
  → sanity checks (non-empty, min entries, shrink guard)
  → Cilium: atomic in-place create/update of CiliumCIDRGroup/abuseipdb
  → Cloudflare: atomic IP-list replace (only when changed) + ensure WAF rule
```

* Synchronizations run every `ABUSEIPDB_SYNC_INTERVAL` (default 6h). At
  startup the first one runs immediately unless both sinks were updated within
  the last interval (judged by the older of the two last-success annotations):
  then it waits out the remainder, so routine rollouts do not spend the 5/day
  API quota, and any newly added exception or protected range is pruned from
  the existing group and list right away without a feed download. The metrics
  endpoint and probes are served before any of this startup work.
* Feed downloads retry network errors and timeouts that happen before
  AbuseIPDB answers, and 5xx answers (3 attempts with backoff). A 429, another
  HTTP error, an unusable `200` body (not `text/plain`, an HTML/JSON error page,
  empty, or over the size limit) or a body that breaks off after a non-5xx
  answer (reset, EOF or timeout mid-download) is not retried, since that call
  has already counted against the daily quota; the next interval tries again.
  An unusable body is counted as `abuseipdb_sync_errors_total{reason="parse"}`,
  a broken-off body under its cause (`timeout` or `network`).
* The same validated list is then applied to each enabled sink:
  * **Cilium:** atomic in-place create/update of `CiliumCIDRGroup/abuseipdb`,
    never delete/recreate, respecting `resourceVersion` (no enforcement gap).
  * **Cloudflare:** resolve-or-create the account IP list, compare items and
    only replace them when changed (`PUT .../items` is one atomic asynchronous
    bulk operation; the controller waits for completion and never issues a
    second pending operation), then ensure the managed zone rule exists with
    `ref: abuseipdb` (`ip.src in $abuseipdb`, action `block`). Existing
    customer rules are never modified.
* Cloudflare API calls are retried in-process (3 attempts with backoff) on
  network errors, timeouts, 429 and 5xx, except creation calls (`POST`), which
  could otherwise create duplicates. A 429 waits for its `Retry-After` (seconds
  form) when that is longer than the backoff; above one minute the attempt ends
  and the next interval tries again. List items are read 500 per page (the API
  maximum); a walk stops with an error after 1000 pages.
* If the IP list was replaced but the WAF rule check fails, the Cloudflare sync
  counts as failed (`_sync_success` 0, `_rule_present` 0), but the list itself
  holds fresh data: its last-success timestamp and feed age are updated, so the
  stale check does not empty it again.
* Every apiserver request is bounded by `ABUSEIPDB_HTTP_TIMEOUT`, and a whole
  synchronization by 15 minutes, so a hung call cannot hold the sink lock that
  the per-minute stale check needs.
* One synchronization normally reads and writes the CIDR group once. On a
  `resourceVersion` conflict the synchronizer re-reads it, preserves unrelated
  metadata, and discards a prepared list if another writer changed the entries
  or last-success timestamp. A stale clear rechecks the persisted timestamp
  before retrying. A group created after the synchronizer found none counts as
  such a change. The Cloudflare last-success timestamp is a small JSON merge
  patch with the same version precondition.
* The feed download is capped at 64 bytes per `ABUSEIPDB_LIMIT` entry (1 MiB
  minimum, 64 MiB maximum). The CIDR group is a single object (~19 bytes per
  entry, ~190 KiB at 10k); one above the API server's 3 MiB request limit
  (about 160k entries) is refused with an error naming `ABUSEIPDB_LIMIT`.
  etcd-backed clusters reject objects above ~1.5 MiB (about 78k entries); this
  cluster's k3s uses SQLite.
* Sinks fail independently: a Cloudflare API/rate-limit failure never prevents
  the Cilium update and vice versa. `abuseipdb_sync_success` is `1` only when
  all enabled sinks succeed.
* On any feed failure the **last known good list is retained in both sinks**;
  error metrics and structured logs are emitted. A truncated or malformed
  response is never applied.
* `abuseipdb.io/last-success` (Cilium) and
  `abuseipdb.io/cloudflare-last-success` are stored on the CIDR group, so feed
  age survives pod restarts: on the first successful read, even if the startup
  read failed, the synchronizer republishes the
  `*_last_success_timestamp_seconds` and `*_feed_age_seconds` gauges from these
  annotations, even when the first synchronization afterwards fails (for
  example because the daily blacklist quota is spent).
* When a sink's feed is older than `ABUSEIPDB_MAX_STALE_AGE` (default 24h), the
  documented stale behavior runs per sink: `fail-open` (default) empties that
  sink (Cilium group / Cloudflare list) so no address is blocked on very old
  data; `retain` keeps the last-known-good list. Either way the corresponding
  `*_feed_stale` metric is visible on the dashboard. The check runs every
  minute but never while a synchronization is writing the sinks; a clear that
  fails is retried after 1m, 2m, 4m, … up to every 30m. The Cloudflare clear
  only empties the list; it does not depend on the WAF rule check. It first
  re-reads the persisted Cloudflare timestamp and leaves the list alone if
  another writer refreshed it, or (until a retry succeeds) if the CIDR group
  cannot be read. Cloudflare offers no version precondition, so run only one
  synchronizer per list.
* The shrink guard (`ABUSEIPDB_MAX_SHRINK_PERCENT`) protects a **fresh** list
  against a truncated response. Once the current list is older than
  `ABUSEIPDB_MAX_STALE_AGE`, a smaller list that passed every other check is
  applied (with a warning log) instead of being rejected: otherwise
  `fail-open` would empty the sinks and `retain` would reject a legitimate
  shrink forever.

### Cloudflare Security Events collector

The same binary also feeds the `Blocked Sources` dashboard with the IPs
Cloudflare actually blocked:

* Every `CLOUDFLARE_FIREWALL_POLL_INTERVAL` (default 5m) it queries the
  `firewallEventsAdaptive` GraphQL dataset for **non-overlapping** windows and
  filters to `action = block` (server-side where supported, client-side
  otherwise).
* Events are aggregated per client IP / rule source / rule ID / host / minute
  (with a sampled path, user agent, ASN and country), then pushed to
  `LOKI_PUSH_URL` as `{job="cloudflare-firewall"}`. Labels are bounded; client
  IPs stay in the log body and are parsed at query time.
* A window only advances after **both** the API fetch and the Loki push
  succeed, so a failure is retried and covered by the next poll. A response
  without the configured zone is a failure (`reason="authz"`), not an empty
  window. Recovery
  windows are capped at `CLOUDFLARE_FIREWALL_MAX_WINDOW` (24h). A window ends
  two minutes before the poll, a margin for Cloudflare's analytics ingestion
  (events recorded late would otherwise fall into an already collected
  window). Window edges are whole minutes: groups are stamped with the start of their minute, so a
  minute split across two polls would be pushed twice with the same timestamp
  and Loki would drop one of two identical lines.
* Each window is one unpaginated query of at most `CLOUDFLARE_FIREWALL_LIMIT`
  rows (oldest first) and the window advances afterwards, so later events of a
  window that returned the full limit are not collected (a warning is logged and
  `cloudflare_firewall_truncated_windows_total` is incremented; the
  `Blocked Sources` tile "Cloudflare capped windows" shows it). Cloudflare also
  documents `firewallEventsAdaptive` as adaptively sampled at high volume, and
  every row counts as one request, so the numbers are lower bounds under heavy
  blocking.
* Only one pending Cloudflare list bulk operation is allowed per account; the
  list sink waits for completion and never issues a second one.
* On startup the collector looks back `CLOUDFLARE_FIREWALL_LOOKBACK` (5m). To
  import older events once after an outage, temporarily raise the lookback and
  restart the pod, then revert. The start is aligned to a whole minute, so the
  few minutes re-read after a restart are byte-identical to what the previous
  pod pushed and Loki drops them as duplicates; a longer lookback re-reads (and
  only partly deduplicates) older minutes.

### Configuration (`abuseipdb-sync-config`)

| Key | Default | Meaning |
|---|---|---|
| `ABUSEIPDB_LIMIT` | `10000` | Blacklist size cap (Individual 10k, Basic 100k, Premium 500k) |
| `ABUSEIPDB_SYNC_INTERVAL` | `6h` | Minimum 5m; free tier allows 5 blacklist calls/day |
| `ABUSEIPDB_CONFIDENCE_MINIMUM` | *unset* | Subscriber feature (25–100); unset uses the API default (100) |
| `ABUSEIPDB_MAX_STALE_AGE` | `24h` | Age after which the feed counts as stale |
| `ABUSEIPDB_STALE_BEHAVIOR` | `fail-open` | `fail-open` or `retain` |
| `ABUSEIPDB_MIN_ENTRIES` | `1` | Validated results below this are rejected |
| `ABUSEIPDB_MAX_SHRINK_PERCENT` | `50` | Reject lists that shrink by more than this (when previous ≥ 100) |
| `ABUSEIPDB_CIDRGROUP_NAME` | `abuseipdb` | Runtime group name (the RBAC `resourceNames` and the deny policy's `cidrGroupRef` name `abuseipdb`; change all three together) |
| `ABUSEIPDB_HTTP_TIMEOUT` | `30s` | Timeout for each AbuseIPDB, Cloudflare, Loki and Kubernetes API request |
| `ABUSEIPDB_LISTEN_ADDR` | `:8080` | Metrics and health probe bind address |
| `LOG_LEVEL` | `info` | `debug`, `info`, `warn`, or `error` |
| `CLOUDFLARE_SYNC_ENABLED` | `false` (`true` in `config.yaml`) | Enable the Cloudflare edge sink |
| `CLOUDFLARE_ACCOUNT_ID` | — | Cloudflare account owning the IP list |
| `CLOUDFLARE_ZONE_ID` | — | Zone of `jokelab.dev` (the WAF rule lives here) |
| `CLOUDFLARE_LIST_NAME` | `abuseipdb` | Account IP list resolved/created by name |
| `CLOUDFLARE_MAX_ENTRIES` | `10000` | Sink rejects larger lists (free plan cap; Cilium unaffected) |
| `CLOUDFLARE_RULE_REF` | `abuseipdb` | Stable rule reference; only this rule is ever modified |
| `CLOUDFLARE_FIREWALL_LOG_ENABLED` | `false` (`true` in `config.yaml`) | Enable the Security Events collector (Loki) |
| `CLOUDFLARE_FIREWALL_POLL_INTERVAL` | `5m` | Collector poll interval (minimum 1m) |
| `CLOUDFLARE_FIREWALL_LOOKBACK` | `5m` | First window size on startup (raise temporarily to backfill) |
| `CLOUDFLARE_FIREWALL_MAX_WINDOW` | `1h` (`24h` in `config.yaml`) | Cap on a recovery window after failed polls |
| `CLOUDFLARE_FIREWALL_LIMIT` | `5000` | Max events fetched per window (1–10000) |
| `LOKI_PUSH_URL` | `http://loki.monitoring.svc.cluster.local:3100/loki/api/v1/push` | Loki endpoint for collected blocks. This is also the compiled-in default (since image `0.3.3-r1`); `config.yaml` keeps it set so a rollback to an older image does not fall back to the removed `loki-gateway` Service |

The exception and protected-range lists live in `abuseipdb-sync-files` and are
re-read on every cycle, so Git edits apply without a restart (Reloader only rolls
the Deployment on `abuseipdb-sync-config` or `abuseipdb-sync` Secret changes).
The paths set by `ABUSEIPDB_EXCEPTIONS_FILE` and `ABUSEIPDB_PROTECTED_FILE` are
required. Without those settings, the default files are optional until first
loaded. If a required file disappears or is invalid, the synchronizer skips the
feed download and keeps its last valid filters. Existing stale-feed policy still
applies. Use an empty file to deliberately remove all entries from a filter.

The Deployment uses `Recreate` so an image or configuration rollout does not
overlap two writers to the Cloudflare list. If the first Flux reconciliation
rejects the strategy change because the live Deployment still has
`spec.strategy.rollingUpdate`, clear it together with the type change, then
reconcile:

```bash
kubectl -n abuseipdb patch deployment abuseipdb-sync --type=merge \
  -p '{"spec":{"strategy":{"type":"Recreate","rollingUpdate":null}}}'
```

### Metrics

`abuseipdb_entries`, `abuseipdb_entries_added`, `abuseipdb_entries_removed`,
`abuseipdb_exceptions_removed`, `abuseipdb_protected_removed`,
`abuseipdb_invalid_entries_total`, `abuseipdb_sync_success`,
`abuseipdb_sync_errors_total{reason}`, `abuseipdb_sync_duration_seconds`,
`abuseipdb_last_http_status`, `abuseipdb_last_success_timestamp_seconds`,
`abuseipdb_feed_age_seconds`, `abuseipdb_feed_stale`, `abuseipdb_build_info`.

`abuseipdb_sync_errors_total` reasons: `rate_limited` (HTTP 429), `http`
(other HTTP status failures; `abuseipdb_last_http_status` has the status),
`timeout`, `canceled`, `network`, `parse`, `validation` and `kube` (`canceled` is a graceful shutdown while a call was in flight). `abuseipdb_last_success_timestamp_seconds` and
`abuseipdb_feed_age_seconds` follow the Cilium sink (the `last-success`
annotation and the stale-feed logic); `abuseipdb_sync_success` covers all
enabled sinks.

Cloudflare sink: `abuseipdb_cloudflare_sync_success`, `_entries`,
`_last_success_timestamp_seconds`, `_feed_age_seconds`, `_feed_stale`,
`_sync_errors_total{reason}`, `_bulk_operation_pending`, `_rule_present`.
Error reasons: `network`, `http`, `rate_limited`, `bulk`, `validation`,
`timeout`, `canceled`. `_sync_success`, `_entries`, `_bulk_operation_pending` and
`_rule_present` are not exported until the first Cloudflare push after a pod
start (a push only follows a successful feed download, or a startup prune of a
newly added exception/protected range), so an unknown state
reads as "No data" instead of a false `0`; the timestamp and age gauges are
restored from the annotation, or absent while no Cloudflare success was ever
recorded. On the `AbuseIPDB Security` dashboard the Cloudflare status tiles
show FAILING / 0 only after a push failed in the current process
(`abuseipdb_cloudflare_sync_errors_total` above 0; the counters start at 0) and
the feed-age tiles hide an initial `0`. `_rule_present` is `0` when the rule
check or repair failed (the rule may still exist) and `1` when the last push
confirmed it, creating or re-enabling it if needed; `_bulk_operation_pending`
stays `1` after a failed or timed-out bulk operation until the next successful
push.

Security Events collector: `cloudflare_firewall_collector_success`,
`cloudflare_firewall_collector_errors_total{reason}`,
`cloudflare_firewall_events_total{action,source}`,
`cloudflare_firewall_last_success_timestamp_seconds`,
`cloudflare_firewall_last_window_events`,
`cloudflare_firewall_truncated_windows_total`. Collector error reasons:
`network`, `http`, `rate_limited`, `timeout`, `canceled`, `graphql`, `authz`
and `loki`.

All labels are bounded; individual IPs are never metric labels. Use Loki
(`{namespace="abuseipdb"}`, `{job="cloudflare-firewall"}`, `{job="hubble-flows"}`)
for per-IP investigation.

## Blocked-source visibility (Grafana)

Grafana is the operator-facing UI. Per-IP values are always parsed at query
time and never stored as Prometheus labels.

* **`AbuseIPDB Security`** (`gitops/monitoring/app/dashboards/abuseipdb-security.json`) — feed and
  sink health: entries, feed age, sync status, API status, change counters,
  Cilium drop counters and Cilium health.
* **`Blocked Sources`** (`gitops/monitoring/app/dashboards/blocked-sources.json`)
  — the actual blocked IPs:
  * *Cloudflare edge blocks* — `abuseipdb-sync` polls the Security Events API
    (`firewallEventsAdaptive`) and pushes aggregated blocks to Loki
    (`{job="cloudflare-firewall"}`). This is the layer that sees the **real
    client IPs** for proxied traffic. Requires the API token to carry
    `Zone Analytics: Read` (edit the token in Cloudflare; the token value does
    not change). Security Events retention depends on the plan — query the
    `settings` node to confirm for this zone (it currently allows ~30 days).
    Events are labelled with their Cloudflare `source` so the AbuseIPDB rule
    (`firewallCustom`) is distinguishable from Cloudflare's own WAF blocks
    (`firewallManaged`).
  * *Cilium denials* — Cilium's static Hubble exporter writes DROPPED/ERROR
    flows to `/var/run/cilium/hubble/events.log` (rotated), Alloy tails that
    file and ships it to Loki (`{job="hubble-flows"}`). This covers
    direct-to-origin traffic; for proxied traffic the source is a Cloudflare
    edge address. The dashboard counts only non-reply `DROPPED` flows involving
    `reserved:ingress` (identity 8) whose reason is `POLICY_DENIED` or absent;
    other drop reasons are not shown. Envoy-enforced denials at
    `reserved:ingress` carry **no** `drop_reason_desc` and appear as "No reason
    recorded (Envoy denials, incl. AbuseIPDB)"; the export cannot tell the
    AbuseIPDB deny from other reasonless drops.

Useful LogQL:

```logql
# blocked client IPs at the Cloudflare edge (top 20)
topk(20, sum by (client_ip) (sum_over_time({job="cloudflare-firewall"} | json | unwrap count [$__range])))

# denied source IPs at the Gateway (top 20, same filter as the dashboard table)
topk(20, sum by (flow_IP_source) (count_over_time({job="hubble-flows"} | json | __error__=""
  | flow_verdict="DROPPED" | flow_is_reply!="true"
  | (flow_destination_identity="8" or (flow_source_identity="8" and flow_drop_reason_desc=""))
  | (flow_drop_reason_desc="POLICY_DENIED" or flow_drop_reason_desc="")
  | flow_IP_source!="" | flow_IP_source!="::" | flow_IP_source!~"fe80:.*" [$__range])))

# denials by reason
sum by (flow_drop_reason_desc) (count_over_time({job="hubble-flows"} | json [1h]))
```

```bash
# raw flow file on the node (debugging)
kubectl -n kube-system exec ds/cilium -- tail -20 /var/run/cilium/hubble/events.log
```

Backfill: to import Security Events older than the normal 5-minute window
(after an outage), temporarily set `CLOUDFLARE_FIREWALL_LOOKBACK` to e.g. `24h`
via `kubectl -n abuseipdb patch cm abuseipdb-sync-config`, restart the pod,
then `flux reconcile kustomization abuseipdb --with-source` and restart once
more so future restarts use the normal lookback.

## RBAC, secrets and egress

* ServiceAccount `abuseipdb-sync` + ClusterRole limited to `create` on
  `ciliumcidrgroups` (RBAC cannot scope `create` by name) and `get`, `update`,
  `patch` on `ciliumcidrgroups` named `abuseipdb` only (`resourceNames`). No
  `delete`, no wildcards, no cluster-admin.
* Secrets: SOPS-encrypted Secret `abuseipdb-sync` (`.sops.yaml` matches
  `*-secrets.yaml`) holding `ABUSEIPDB_API_KEY` and `CLOUDFLARE_API_TOKEN`.
  Edit with `sops gitops/platform/abuseipdb/abuseipdb-secrets.yaml`;
  never commit plaintext.
* The Cloudflare token is a **separate least-privilege token** (do not reuse the
  DDNS token): `Account Filter Lists: Edit` + `Zone WAF: Edit` +
  `Zone Analytics: Read`, scoped to the `jokelab.dev` account/zone. Leave Client
  IP filtering and TTL unset (dynamic WAN IP; no expiry). Editing the token's
  permissions keeps the token value, so no secret change is needed.
* Egress is allow-listed: DNS, `api.abuseipdb.com:443` and
  `api.cloudflare.com:443` (Cilium FQDN policy), the Loki pod in
  namespace `monitoring` on port **3100** (there is no nginx gateway in front
  of Loki), and the `kube-apiserver` entity only. The
  monitoring namespace's default-deny explicitly admits the `abuseipdb`
  namespace to the Loki pod on that port
  (`gitops/monitoring/platform/network-policies.yaml`).
* Ingress: Prometheus scrape from namespace `monitoring` only. The pod runs
  non-root, read-only rootfs, all capabilities dropped, `RuntimeDefault`
  seccomp, no host access.
* The Cilium agent writes the flow export file on the node; Alloy mounts
  `/var/run/cilium/hubble` read-only (no write access, no host networking).

## Staged rollout

> All four stages below have been executed on this cluster; keep them as the
> rebuild / re-verification procedure (e.g. after a cluster rebuild or an
> expiration of the Cloudflare test subscription).

### Stage 1 — build and review

```bash
cd images/abuseipdb-sync && go vet ./... && go test ./...
# a Go/Dockerfile change needs a new APP_VERSION or IMAGE_REVISION in the
# Dockerfile (the workflow fails otherwise); push to main triggers
# .github/workflows/build-abuseipdb-sync.yaml, which publishes a signed and
# attested image through .github/workflows/publish-image.yaml
# then pin the `<tag>@<digest>` from the workflow summary in deployment.yaml
# (Renovate opens that PR too); Kyverno's verify-homelab-images checks the signature
```

### Stage 2 — deploy the synchronizer (Cloudflare edge sink activates)

The SOPS-encrypted secret already holds both credentials. On a rebuild, populate
or rotate them with:

```bash
sops gitops/platform/abuseipdb/abuseipdb-secrets.yaml
# (only for a new image: build and pin it as in Stage 1)
# then commit, and:
flux reconcile kustomization flux-system --with-source
flux get kustomizations | grep abuseipdb
kubectl -n abuseipdb get pods
kubectl get ciliumcidrgroups
kubectl get ccg abuseipdb -o yaml
```

Because `CLOUDFLARE_SYNC_ENABLED=true`, the first successful sync also creates
the account IP list and the zone WAF custom rule. Verify in the dashboard
(`AbuseIPDB Security` → Cloudflare row) or directly:

```bash
# from inside the network with the token available
curl -s "https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID/rules/lists" \
  -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" | jq '.result[] | {name, kind, numitems}'
curl -s "https://api.cloudflare.com/client/v4/zones/$CLOUDFLARE_ZONE_ID/rulesets/phases/http_request_firewall_custom/entrypoint" \
  -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" | jq '.result.rules[] | {ref, action, expression, enabled}'
```

Verify: entry count, `abuseipdb.io/last-success` and
`abuseipdb.io/cloudflare-last-success` annotations, exceptions and protected
ranges subtracted, metrics scraped (`abuseipdb_entries`,
`abuseipdb_feed_age_seconds`, `abuseipdb_cloudflare_*`), Flux inventory does
**not** contain the CCG:

```bash
flux get kustomization abuseipdb -o yaml | grep -i inventory -A5
# expected: no CiliumCIDRGroup in the inventory
```

### Stage 3 — controlled deny tests (do NOT skip)

**Cloudflare edge (real client IP).** Temporarily add the controlled client's
public IP to the runtime Cloudflare list (e.g. via the Cloudflare dashboard or
the API), then request the site. Expected: a Cloudflare block response and **no
request in the origin logs / WAF dashboards**. Remove the temporary item
afterwards and let the next sync reconcile it (or clear it via the API).

**Cilium (direct path).** From a client whose source IP reaches Cilium directly
(bypassing Cloudflare, e.g. `curl --resolve www.jokelab.dev:443:192.168.50.201`
from the LAN with a public source), temporarily put that IP into the runtime
Cilium group only (not into Git). The merge patch replaces the whole list, so
the feed entries are not enforced until the group is restored:

```bash
kubectl patch ccg abuseipdb --type=merge -p '{"spec":{"externalCIDRs":["<TEST-CLIENT-IP>/32"]}}'
curl -sS -o /dev/null -w '%{http_code}\n' https://www.jokelab.dev/   # expect 403 from Envoy
hubble observe --last 20 --verdict DROPPED
```

Then restore by forcing a synchronization and confirm 200 again. A plain
restart does not sync while both sinks are younger than one interval, so drop
the last-success annotation first (this spends one blacklist call):

```bash
kubectl annotate ccg abuseipdb abuseipdb.io/last-success-
kubectl -n abuseipdb rollout restart deploy/abuseipdb-sync
```

If the test IP cannot reach Cilium directly, verify at least that the deny
matches nothing while the group is empty.

### Stage 4 — enable the real deny policy

`abuseipdb-ingress-deny.yaml` is listed in
`gitops/infrastructure/configs/cilium/kustomization.yaml` (Stage 4 applied).
Verify the policy and that legitimate traffic still works:

```bash
kubectl get ciliumclusterwidenetworkpolicies
kubectl get ciliumclusterwidenetworkpolicy deny-abuseipdb-ingress -o yaml | head -40
# proxied path (real client through Cloudflare) and direct-to-LB path
curl -s -o /dev/null -w '%{http_code}\n' https://www.jokelab.dev/
curl --resolve www.jokelab.dev:443:192.168.50.201 -o /dev/null -w '%{http_code}\n' https://www.jokelab.dev/
```

To prove the Cilium deny mechanism itself without touching the 10,000-entry
group, apply a temporary deny for a controlled LAN source, test, then delete it
(keep `enableDefaultDeny: false` so it cannot flip the ingress endpoint into
default-deny):

```yaml
apiVersion: cilium.io/v2
kind: CiliumClusterwideNetworkPolicy
metadata:
  name: abuseipdb-test-deny
spec:
  endpointSelector:
    matchExpressions:
      - key: reserved:ingress
        operator: Exists
  ingressDeny:
    - fromCIDRSet:
        - cidr: 192.168.50.43/32   # the controlled test client
  ingress:
    - fromEntities: [all]
  enableDefaultDeny:
    ingress: false
```

Direct requests from that client must return Envoy `403`; deleting the test
policy restores `200` immediately.

## Acceptance checks

| Scenario | Expected |
|---|---|
| Source not listed | reaches Gateway → Caddy → Coraza → app |
| Source listed, proxied traffic | Cloudflare edge Block (403 with `cf-ray`); request never reaches origin |
| Source listed, direct path | Envoy 403 before Caddy/Coraza; app untouched |
| Listed in feed but in `exceptions.txt` | removed by the synchronizer from both sinks; allowed |
| AbuseIPDB API failure | last-known-good list retained in both sinks; error metric/log; dashboard shows failure |
| AbuseIPDB quota exhausted (429) | sink lists unchanged; sync status FAILING until the 00:00 UTC reset |
| AbuseIPDB works but Cloudflare API fails | Cilium sink still updates; `abuseipdb_cloudflare_sync_success=0` and reason counter increments |
| Feed older than `ABUSEIPDB_MAX_STALE_AGE` | corresponding `*_feed_stale=1`; `fail-open` clears that sink |
| Malformed/truncated response | both sinks unchanged; `abuseipdb_invalid_entries_total` increments |
| Cloudflare bulk operation pending | `abuseipdb_cloudflare_bulk_operation_pending=1` while awaited (2 min), and left at 1 after a failed or timed-out operation until the next successful push; the next interval retries |
| Cloudflare analytics permission missing | `cloudflare_firewall_collector_errors_total{reason="authz"}`; feed sync unaffected |
| Flux reconcile | dynamic CCG untouched (never in inventory) |
| Pod restart | synchronization deferred until the older sink is one interval old (immediate when either sink is older); feed ages preserved from annotations |
| Per-IP visibility | `Blocked Sources` lists the blocked client IP (Cloudflare) and/or denied source (Cilium) |

## Rollback

Fastest enforcement rollbacks (effective immediately, no restarts):

```bash
# Cilium side (after Stage 4). Flux re-applies the CCNP at the next
# infra-configs reconcile; make it permanent with the GitOps rollback below.
kubectl delete ciliumclusterwidenetworkpolicy deny-abuseipdb-ingress

# Cloudflare side: disable/delete the managed custom rule (dashboard or API).
# The rule is identified by ref "abuseipdb"; deleting only the list leaves a
# dangling reference, so remove/disable the rule first. The next Cloudflare
# push re-creates or re-enables the rule, so also set
# CLOUDFLARE_SYNC_ENABLED: "false" (below) to keep it off.
curl -X DELETE "https://api.cloudflare.com/client/v4/zones/$CLOUDFLARE_ZONE_ID/rulesets/$RULESET_ID/rules/$RULE_ID" \
  -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN"
```

To stop updating the Cloudflare list without changing edge enforcement: set
`CLOUDFLARE_SYNC_ENABLED: "false"`, commit, reconcile (the list and rule stay as
they are and are no longer refreshed or stale-cleared; the Cilium sink keeps
syncing). `ABUSEIPDB_STALE_BEHAVIOR: "retain"` keeps the last list in both
sinks when the feed goes stale instead of emptying them. To remove the
Cloudflare rule and list entirely, delete the rule first, then the list (the
list cannot be deleted while referenced).

GitOps rollback: remove `- abuseipdb-ingress-deny.yaml` from
`gitops/infrastructure/configs/cilium/kustomization.yaml`; Flux prunes the CCNP.

Full removal: delete `gitops/clusters/taskflow/abuseipdb.yaml`, its entry in
`gitops/clusters/taskflow/kustomization.yaml`, the `abuseipdb` entry in the
`dependsOn` of `gitops/clusters/taskflow/reloader.yaml` (Reloader would wait
for it forever), the deny policy (GitOps rollback above), the
`gitops/platform/abuseipdb/` directory and the monitoring
entries (`gitops/monitoring/app/abuseipdb.yaml`, both dashboards,
`allow-abuseipdb-sync-to-loki`; `grep -rl abuseipdb gitops` lists the
remaining references), then delete the leftover runtime objects manually:
`kubectl delete ccg abuseipdb`, and the Cloudflare rule + list.

## Troubleshooting

| Symptom | Check |
|---|---|
| Pod `CrashLoopBackOff` with "ABUSEIPDB_API_KEY is empty" | Secret not populated; run `sops <secret file>` |
| Pod `CrashLoopBackOff` with "CLOUDFLARE_API_TOKEN is empty" | Same secret, `CLOUDFLARE_API_TOKEN` key |
| `abuseipdb_last_http_status=401/422` | Bad AbuseIPDB key or unsupported `ABUSEIPDB_CONFIDENCE_MINIMUM` (<100 requires subscription) |
| `abuseipdb_last_http_status=429` | Daily API limit reached (free tier 5/day); next window resets at 00:00 UTC |
| `abuseipdb_sync_errors_total{reason="parse"}` with `abuseipdb_last_http_status=200` | AbuseIPDB answered with an unusable body (HTML/JSON error page, wrong content type, empty or oversized); the log line has the details. Not retried until the next interval |
| `abuseipdb_cloudflare_sync_errors_total{reason="http"}` | Token missing `Account Filter Lists: Edit` / `Zone WAF: Edit`, wrong account/zone ID, or a list name collision with a non-IP list |
| `abuseipdb_cloudflare_sync_errors_total{reason="rate_limited"}` | A bulk operation is still pending (only 1 per account); the next sync retries |
| `abuseipdb_cloudflare_sync_errors_total{reason="bulk"}` | Bulk operation failed or exceeded the 2m wait; check the Cloudflare audit log and the next sync |
| `abuseipdb_cloudflare_sync_errors_total{reason="validation"}` | List exceeds `CLOUDFLARE_MAX_ENTRIES` (free plan: 10,000) |
| Sync errors `kube` | Cilium CRDs missing or RBAC; check `kubectl auth can-i create ciliumcidrgroups --as=system:serviceaccount:abuseipdb:abuseipdb-sync` |
| DNS/FQDN egress failures | CoreDNS labels changed, Cilium DNS proxy blocked, or CoreDNS `autopath` enabled (its namespace-suffixed answers never match the `toFQDNs` rules; see `gitops/infrastructure/controllers/coredns/release.yaml`) |
| Envoy 403 for everyone | CCNP references the group but group is misconfigured; check `cilium-dbg policy get` and the group contents |
| Group owned by something else | Synchronizer refuses to overwrite a group without `app.kubernetes.io/managed-by=abuseipdb-sync` |
| Cloudflare rule does not block | Rule disabled, expression drifted, or another zone rule skips/challenges first; check the entry point ruleset order |
| `cloudflare_firewall_collector_errors_total{reason="authz"}` | Token lacks `Zone Analytics: Read` (edit the token; value unchanged), or `CLOUDFLARE_ZONE_ID` is wrong |
| `...{reason="loki"}` / push timeout | The push goes to the Loki pod on port **3100**; both the `abuseipdb-sync-egress` policy and the monitoring namespace's `allow-abuseipdb-sync-to-loki` must name that pod and port; check `kubectl -n monitoring get cnp allow-abuseipdb-sync-to-loki -o yaml` and `LOKI_PUSH_URL` |
| `...{reason="http"}` on the collector | GraphQL response shape changed (all fields are strings); check the error text — it now includes the JSON decode error |
| Cloudflare list append fails with "maximum number of items" | Account is at the 10,000-item free-plan cap; the sink never exceeds `CLOUDFLARE_MAX_ENTRIES`, so this only happens during manual testing |
| "Proxied" curl returns `server: envoy` | Workstation `/etc/hosts` maps the hostnames to the Cilium LB; use `curl --resolve www.jokelab.dev:443:<cloudflare-ip>` to test the edge |
| Sync shows FAILING after several restarts | Free-tier blacklist quota (5/day) consumed; lists are retained and sync resumes after 00:00 UTC |

## Scalability notes

Since Cilium 1.17 a `CiliumCIDRGroup` allocates a single security identity for
the whole group and integrates with the ipcache, so lists of ~100k CIDRs are
supported. Measured on this cluster with the full 10,000-entry group active:
`cilium_bpf_map_pressure` ≈ 2 %, zero failing controllers, all scrape targets
up. The dashboard surfaces `cilium_bpf_map_pressure`,
`cilium_controllers_failing` and `cilium_policy_endpoint_enforcement_status` so
impact can be measured before any tuning; do not tune Cilium preemptively.

The Cloudflare free plan caps a custom list at 10,000 items (empirically
confirmed: appending beyond the cap fails the asynchronous bulk operation with
"This account has reached the maximum number of items"). `CLOUDFLARE_MAX_ENTRIES`
enforces the same bound in the controller; Pro/Business do not raise it, only
Enterprise does (500k).
