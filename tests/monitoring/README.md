# Monitoring tests

Offline checks for the Grafana dashboards, the Alloy/Loki/VictoriaMetrics configuration and the
WAF-derived metrics. They are orchestrated by
`images/taskflow-caddy-coraza/tests/validate-configs.sh` (CI: `validate-waf-config.yaml`),
which also validates the WAF ConfigMaps.

Run without Docker (Ruby, Helm and Kustomize/kubectl only):

```sh
ruby tests/monitoring/validate-dashboards.rb gitops/monitoring/*/dashboards/*.json
ruby tests/monitoring/validate-dashboard-provisioning.rb "$PWD"
ruby tests/monitoring/validate-monitoring-configs.rb
ruby tests/monitoring/validate-startup-scope.rb
ruby tests/monitoring/validate-dashboards-test.rb
ruby tests/monitoring/validate-dashboard-versions.rb
ruby tests/monitoring/validate-dashboard-versions-test.rb
```

Every dashboard query (panels, collapsed rows, annotations, `label_values()` selectors) is parsed
offline by `query-parse/` with the parser modules the cluster runs: Loki's LogQL parser (`go.mod`
pins the deployed Loki, v3.7.11) and VictoriaMetrics' MetricsQL parser (v0.87.6, the version
VictoriaMetrics v1.159.0 builds with, so `increase_pure` and `topk_max` are accepted where PromQL
would reject them). It needs Go and module downloads, not Docker or a cluster:

```sh
(cd tests/monitoring/query-parse && go test ./... && go run . ../../../gitops/monitoring/*/dashboards/*.json)
```

Grafana variables are replaced first (`$__range` 6h, `$__interval` 5m, `$__rate_interval` 2m,
dashboard variables `.*`). Loki annotations may use either a log selector or a
metric expression. `go test` also feeds known-invalid queries, which must fail.
`validate-configs.sh` runs it and fails when the pinned Loki module's major.minor differs from
the deployed release (patch drift is only reported). Renovate does not bump this `go.mod`: on a
Loki minor upgrade, update the `require` and re-copy the `replace` lines from that Loki tag's
`go.mod` (Go does not apply a dependency's replaces).

`validate-dashboard-versions.rb` needs network access but no Docker or cluster. It finds the
upstream versions the dashboard docs name (`SOURCE.md`, panel descriptions and text panels, this
README), written as `<Component> vX.Y.Z` with an optional `(chart A.B.C`, and fails
when a mention's major.minor differs from what the repository deploys. Deployed versions come from
the Git pins: the chart `appVersion` from the HelmRepository index, or from the OCI chart's config
blob fetched at the pinned digest. Patch drift is printed as a note and allowed, because Renovate
automerges patch updates; a minor update (manual) fails until the dashboards are re-checked against
it and the mentions updated. The components and their pins are listed in `COMPONENTS` at the top of
the script.

The `validate-waf-dashboard-metrics.py`, `validate-alloy-metrics.sh` and Loki query checks start
disposable containers and need Docker. `verify-dashboards-live.py` queries a running cluster.

`validate-configs.sh` pins the test Loki image by tag and multi-platform digest.
Renovate tracks it in the Logging Stack group for review. Keep the image tag aligned
with the Loki chart's app version; the suite checks the running image against the
deployed version. `LOKI_IMAGE` can override the test image for migrations.

The suite puts Alloy and Loki on a disposable Docker bridge and publishes their
test endpoints on dynamic loopback ports. To run `validate-alloy-metrics.sh` alone,
set `LOKI_URL` to a disposable Loki reachable from the host. For a host-only
loopback URL, also set `LOKI_DOCKER_NETWORK` to Loki's Docker network and
`ALLOY_LOKI_URL` to Loki's base URL from that network.

`verify-dashboards-live.py --ranges all` runs the live query sweep at 1h, 6h, 24h, 7d, 14d and
30d (or `--ranges 7d,30d`). Each query uses the step Grafana would send: the panel's or
annotation's min interval, else the datasource's 30s, against `range / maxDataPoints` (1000
unless the panel sets it) rounded with Grafana's interval table, and range queries are aligned
to that step. VMSingle sizes a query by its requested points (`-search.maxMemoryPerQuery`), so
the step decides whether a long range fails. Errors at any range fail the run; queries slower
than `--slow` (15s) are warnings; EMPTY is listed for the first range only. Pointed at the
dashboards from before 2026-12-13 it reports the four queries (three panels and the rollout annotation shared by three dashboards) that failed at
13-30 days then.

`validate-alloy-metrics.sh` also feeds the TaskFlow backend's console output through the
shipped backend pipeline: `fixtures/taskflow-backend-*.txt` are real captures (prod profile,
Spring Boot 4.2; paths and JVM options sanitised) of the plain pattern and of the ECS JSON
the prod profile writes, each a normal run and a failed start with stack traces, plus a
generated stream that mixes both. Every record must reach Loki as exactly one entry (stack
traces reassembled, JSON lines never glued onto a previous record) and Loki must detect the
ECS records' nested `log.level`. Recapture them when the backend's log format changes.

`validate-alloy-metrics.sh` also feeds synthetic platform logs through the shipped
Alloy pipeline. Only the exact legacy Kyverno client-go INFO warnings are dropped
in the four controller streams; unrelated warnings/errors, changed messages,
other namespaces/applications/containers and retained ANSI bodies must survive.
Fixtures preserve Kubernetes-style LF/CRLF terminators through a JSON decoding
wrapper; testing only file tails would miss their newline-handling difference.

`python3 tests/monitoring/validate-nginx-dns-startup.py` renders the pinned Trivy
and Loki charts, checks the namespace allowlist (application namespaces plus `trivy-system`) and unchanged scanner
budgets, and starts the pinned frontend image with `--network none`. A negative
control checks that the old config fails on DNS lookup; the revised config must serve
`/index.html` without DNS or a backend. This checks startup resilience, not runtime
DNS recovery or upstream access. The render checks (`validate-startup-scope.rb`) also
ensure the frontend's literal resolver IP matches the CoreDNS Service IP, that the
Loki gateway stays disabled, that Alloy, the Grafana datasource and `abuseipdb-sync`
use the Loki Service URL, and that both network policies between `abuseipdb-sync`
and Loki match the rendered Loki pod's labels and port.
Docker needs read access to the pinned private frontend image in GHCR; CI logs in
with its existing package-read credential. No Kubernetes resources are created.

`python3 tests/monitoring/validate-alloy-discovery.py` evaluates the shipped
discovery/relabel rules in the real Alloy image with synthetic Kubernetes metadata
(no cluster access). It checks legacy `app` and standard label routing, standard-name
precedence, backend multiline isolation, and that WAF logs cannot bypass their own
pipeline. Trivy operator/server diagnostics and Loki's own logs are kept, but
scanner/collector job report payloads are dropped. It also renders the pinned
Alloy chart to check namespace-scoped pod-log RBAC and the Trivy bootstrap dependency.
