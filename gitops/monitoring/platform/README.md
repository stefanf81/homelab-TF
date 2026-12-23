# Monitoring deployment safety

The stack evaluates the bundled VMRule recording rules every minute through
VMAlert and writes their results to VMSingle. This supplies the precomputed
CPU/memory/workload series used by the bundled Kubernetes dashboards. Allow a
few evaluation cycles after deployment for dependent rules and rate windows.

**Notifications (REL-01).** VMAlert sends every firing alert to a single
VMAlertmanager. Its routing tree is in `release.yaml` (`alertmanager.config`):
alerts with `severity="critical"` or `notify="true"` go to the `phone` webhook,
everything else (most bundled rules, until tuned) and `Watchdog` go to
`blackhole`. The webhook URL is read with `url_file` from the SOPS Secret
`alertmanager-receivers` (`alertmanager-secrets.yaml`); the committed value is a
placeholder on a closed local port, so nothing is delivered until it is set:

```bash
sops gitops/monitoring/platform/alertmanager-secrets.yaml   # phone-url: https://ntfy.sh/<topic>?template=alertmanager
```

After Flux applies the Secret, open a local port-forward in one terminal:

```bash
kubectl -n monitoring port-forward svc/vmalertmanager-victoria-metrics-k8s-stack 9093
```

From the repository root in another terminal, run `scripts/test-alert-delivery.sh`
(Python 3 and curl). It sends a uniquely named critical alert that expires after
five minutes. An accepted POST proves the API received it. Confirm the same
`DeliveryTest_…` ID at the configured receiver after the 30-second group wait,
then stop the port-forward. If it never arrives, check for silences or inhibition
and inspect Alertmanager's webhook failures.

Logging pipeline rules are in `../logging/alert-rules.yaml`.

## Persistent vmagent queue

`vmagent.spec.statefulMode` gives each vmagent pod a persistent 2Gi Proxmox CSI
volume. The remote-write queue is capped at 1Gi per destination, leaving space
for filesystem overhead. Once full, the queue can discard its oldest data; this
is finite outage buffering, not a backup.

The first deployment changes vmagent from a Deployment to an operator-managed
StatefulSet. Apply while VMSingle is healthy and the existing remote-write queue
is drained: the old `emptyDir` backlog cannot be migrated into the new PVC.
Let the operator manage the transition; do not delete pods/PVCs manually. Verify
one active collector and a Bound queue PVC after reconciliation.

## Single-writer updates and browser security

The stack and Alloy explicitly use client-side apply for Helm upgrades. Its
strategic merge removes server-defaulted `rollingUpdate` fields when switching
to `Recreate`; server-side apply failed this migration even with an explicit null.
Fresh chart rendering alone does not test upgrades of existing Deployments.

vmagent has a 512Mi process limit and a 128MiB internal cache/queue budget. The
previous 256Mi limit OOMKilled it during persistent-queue startup and failed-write
retries. Monitor actual RSS after recovery; internal budgets are not total RSS caps.

VMSingle runs with a 1536Mi process limit (`768Mi` request), a fixed `384MiB`
`memory.allowedBytes` cache budget, four concurrent queries and a 64MiB per-query
memory budget after a recovery-time OOM at 1Gi. Expensive queries may queue or be
rejected rather than exhausting the process.

Alloy uses `Recreate` because its one PVC contains WAL and file positions. Grafana
also uses `Recreate` for its SQLite PVC. `ReadWriteOnce` restricts nodes, not the
number of writers on one node. These updates intentionally trade a short outage
for exclusive storage access; Alloy configuration-only changes still hot-reload.

On an empty Grafana database, the first GitHub login creates the account
(`auth.github.allow_sign_up: true`). Only GitHub account ID 17823566
(`stefanf81`; an ID, because a renamed login can be claimed by someone else) gets a role;
`role_attribute_strict` rejects every other GitHub account before a user is
created. Never relax either role setting while sign-up is on.

Grafana reads datasources once, in an init container. Keep every hand-written
`grafana_datasource` ConfigMap in this directory so it exists before the pod
starts, and list it in Grafana's Reloader annotation in `release.yaml`.

Grafana's cookies are Secure with SameSite=Lax, preserving GitHub OAuth redirects.
Public (externally shared) dashboards are switched off (`public_dashboards.enabled:
false`): a shared dashboard would be served without a login, past the GitHub login
restriction. This also stops serving any share created earlier in the UI.
Grafana, Loki and Alloy send no usage statistics to Grafana Labs
(`analytics.reporting_enabled: false`, Alloy `--disable-reporting`), and Grafana
does not check grafana.com for new Grafana or plugin versions.

## Disk and log safety

Alloy's 30-minute WAL expiry is an age limit, not a byte-size limit. At roughly
0.57 MiB/s the 1Gi `alloy-data` PVC can fill before expiry, especially while Loki
is unavailable. Monitor PVC usage on Logging pipeline and size storage for peak
traffic/outages. Loki's filesystem retention similarly is not a free-space guard.

The audit pipeline redacts credential header **values** (including Set-Cookie)
and selected query-parameter values, rejects malformed audit JSON, and normalises
method labels to the usual methods plus OTHER. It cannot sanitise records already
stored in Loki or raw Kubernetes stdout; assess old credential-bearing evidence
and rotate affected credentials if necessary. No historical logs are deleted by
these changes.

## k3s metric ownership

k3s exposes kubelet metrics on both its API server endpoint and the node scrape.
The API server scrape drops `kubelet_.+` so kubelet/volume metrics come only from
`job="kubelet"`. In particular, `kubelet_volume_stats_*` from `job="apiserver"`
would otherwise have `namespace="default"` and the real namespace in
`exported_namespace`, duplicating every PVC in dashboards and alerts.
API server metrics and the existing histogram filters are unchanged. Historical
duplicate series remain in the TSDB until retention expires; range queries over
older data should select `job="kubelet"` for kubelet metrics.

## Validation

`images/taskflow-caddy-coraza/tests/validate-configs.sh` requires Docker,
Helm, Ruby, Python 3 and kubectl. It renders the pinned charts without applying
anything, tests MetricsQL in a disposable TSDB, and runs synthetic audit secrets
through real Alloy/Loki containers. Assertions cover JSON validity, redaction,
evidence preservation and method-label cardinality. No production secrets or
production telemetry are used by the fixture tests.
