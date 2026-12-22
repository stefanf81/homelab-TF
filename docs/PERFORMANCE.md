# TaskFlow — Resource Sizing and Tuning

The current sizing and tuning decisions for the workloads, and the evidence behind them.
The values themselves live in the manifests (with comments); this document records why
they are what they are, so a later change can be checked against the reasoning. Node and
Proxmox host tuning is in [`NODE_HOST_TUNING.md`](NODE_HOST_TUNING.md); open performance
items are in [`BACKLOG.md`](BACKLOG.md).

---

## 1. Backend JVM (`gitops/apps/taskflow/backend.yaml`)

```yaml
# backend.yaml — sizing and GC/logging owned by the deployment (excerpt)
env:
  - name: JAVA_TOOL_OPTIONS
    value: >-
      -XX:ActiveProcessorCount=2 -XX:MaxRAMPercentage=50.0
      -XX:+UseG1GC -XX:MaxGCPauseMillis=100 -XX:G1PeriodicGCInterval=300000
      -XX:+ExitOnOutOfMemoryError -XX:+UseStringDeduplication
      -XX:+ExplicitGCInvokesConcurrent
      -XX:MaxDirectMemorySize=256m -XX:MaxMetaspaceSize=256m
      -Xlog:gc*:file=/var/log/taskflow/gc.log:time,uptime,level,tags:filecount=5,filesize=10m
      -XX:+HeapDumpOnOutOfMemoryError -XX:HeapDumpPath=/var/log/taskflow
resources:
  requests: { cpu: "500m", memory: "768Mi" }
  limits:   { memory: "1280Mi" }   # Burstable; deliberately no CPU limit
```

- **The deployment owns JVM sizing.** The image must not add competing sizing flags: an
  earlier image's `MaxRAMPercentage`/`MaxDirectMemorySize` silently overrode the deployment's
  values. Contract: `BACKEND_INTEGRATION_CONTEXT.md`.
- **50 % heap** (640 MiB at the 1280Mi limit; 1 GiB at 2Gi until 2026-12-21). Sized by the
  mixed load test in taskflow-enterprise BENCHMARKS.md §98: up to 2,150 req/s, heap used
  peaked at 147-168 MiB and the live set after GC at <=146 MiB whatever the maximum heap,
  512 MiB and 1 GiB heaps performed identically, and RSS stayed at 480-540 MiB (~370 MiB
  off-heap). 75 % would leave too little for Netty/Lettuce
  direct buffers, metaspace and ~200 thread stacks and risk a cgroup OOM kill. Direct memory
  and metaspace are capped; other native allocations are not, so an OOM is still possible
  under real load.
- **The heap grows on demand and is handed back** (2026-12-19). `AlwaysPreTouch` with
  `InitialRAMPercentage=50.0` committed and touched the whole 1 GiB heap at start, so the pod
  sat at ~1.15 GiB around the clock while the heap peak is ~221Mi. Without them the initial
  heap is 1/64 of the limit (32 MiB) and grows as needed; `G1PeriodicGCInterval=300000` runs
  a concurrent cycle after 5 idle minutes and uncommits what a burst grew (JEP 346). The
  maximum and limit were unchanged by that step (they shrank later, see above). Cost: more
  GC pauses while booting (taskflow-enterprise BENCHMARKS.md §65: 33 → 54).
- **`ExplicitGCInvokesConcurrent`, not `DisableExplicitGC`** (taskflow-enterprise
  BENCHMARKS.md §97): the JDK calls `System.gc()` to free unreachable direct buffers at
  `MaxDirectMemorySize`; with explicit GC disabled that allocation failed and
  `ExitOnOutOfMemoryError` restarted the pod. `ParallelRefProcEnabled` is G1's default.
- **No CPU limit** (see §2.2); `ActiveProcessorCount=2` keeps GC and pool sizing stable.

---

## 2. Data tier and CPU

### 2.1 PostgreSQL memory and `effective_cache_size`

`shared_buffers=128MB` already holds the whole dataset (~17 MB; the container peaked at
102Mi over 14 days, 2026-10-22, and 140 MiB under the §2.4 load test with the 12/12 pool).
The 512Mi limit (768Mi until 2026-12-19; request == limit, but Burstable QoS without a CPU limit) covers
`shared_buffers` + `wal_buffers` + three autovacuum workers at `autovacuum_work_mem=32MB` +
26 connections (two backend pools during a rollout + exporter) + `/dev/shm`, with `work_mem`
sorts as the remaining headroom. `effective_cache_size=256MB` is a planner hint for shared
buffers plus OS page cache, and inside the cap that is ~128 + ~128 MB; overstating it (it was once 1152MB in a
1 GiB container) makes index scans look artificially cheap. Raise `shared_buffers` and the
limit together if the data approaches ~100 MB.

### 2.2 No CPU limits on long-running services

The backend, Postgres, Redis and the other services request CPU but have no CPU limit: a CFS
quota throttles bursts (JVM start-up, GC, checkpoints, autovacuum) even on an idle node, while
the request already guarantees the share under contention. Burstable QoS does not throttle; a
CPU limit does. Rationale and measurements: `reports/PERF_DEEP_DIVE_2026-10.md` §3.

### 2.3 Redis is ephemeral (accepted)

`/data` is an `emptyDir`, and RDB and AOF are explicitly off (`--save ""`, `--appendonly no`),
so there are no fork/bgsave memory spikes. A Redis restart therefore starts with a cold cache
and the backend falls back to PostgreSQL until it warms. If that ever shows up in the
PostgreSQL metrics, back Redis with a small Proxmox CSI PVC and `appendonly yes`.

### 2.4 HikariCP pool 12/12 and `max_connections=80`

The image's prod profile fixes the pool at 25; `backend-config` overrides it to 12/12
(`SPRING_DATASOURCE_HIKARI_MINIMUMIDLE`/`MAXIMUMPOOLSIZE`). Production used at most 1
active connection in 14 days (2026-12-14) and opened 1,346 replacement connections a day
keeping 25 alive.

Benchmark (2026-12-14): restored copy of production, the deployed backend digest as
`taskflow_app`, PostgreSQL 19 at 768Mi, Redis; k6 closed model (0.2-0.6 s think time)
mixing catalog, barbers, ratings, shop, busy-slots, admin listing and bookings; 5, 15, 30
and 50 users (up to ~118 req/s); fresh database per run, two runs per configuration. The
backend ran x86-emulated on a Mac (start-up ~40 s against ~6 s on the node), so absolute
latencies are pessimistic; the comparison is what counts.

| Pool | Max active | Pending / timeouts / 5xx | Connections opened under load | Mean acquire | PostgreSQL memory peak | p95 at 30 / 50 users |
|---|---|---|---|---|---|---|
| 25/25 (image default) | 4, 11 | 0 / 0 / 0 | 0 | 2.3, 3.7 ms | 131, 174 MiB | 43-274 / 20-60 ms |
| **12/12 (chosen)** | 4, 6 | 0 / 0 / 0 | 0 | 1.8, 1.9 ms | 119, 140 MiB | 49-60 / 14-25 ms |
| 4/12 (elastic) | 7, 7 | 0 / 0 / 0 | 8 per run | 2.6, 2.5 ms | 129, 161 MiB | 31-88 / 16-37 ms |

Throughput and bookings were equal for all three (~43 req/s over the run, ~880 bookings).
p95 differences at 5-15 users are JIT warm-up noise (the first stages of every run) and do
not separate the configurations. The elastic pool shrank back to 4 after 11 idle minutes,
but grew by 8 connections at every burst; 12/12 never waited and halves the idle
connections. If `hikaricp_connections_pending` is ever above 0, raise both values together.

During a `RollingUpdate` (`maxSurge: 1, maxUnavailable: 0`) the surge pod opens its pool
while the old pod still holds its own through the `preStop` drain: 12 + 12 + 2 exporter =
26 (52 with the old 25-pool, which logged `FATAL: sorry, too many clients already` against
the earlier limit of 50). `max_connections=80` stays so the pool can grow without a
PostgreSQL restart; `taskflow_app` has `CONNECTION LIMIT 60` (`scripts/postgres/roles.sql`).
Revisit if the backend ever runs more than one replica.

### 2.5 PostgreSQL storage

`postgres-data` is a 10Gi PVC on `proxmox-csi-db` (`cache: none`, `noatime`), on the host's
local SSD rather than network storage. The previous `proxmox-csi` (`cache: writethrough`) PV
is `Retain`, so its Proxmox disk stays until it is deleted by hand. Proxmox CSI attaches PV
disks with `backup=0`: VM backups exclude this data (backups are REL-02 in the backlog).

---

## 3. Smaller decisions

| # | Item | Where | Decision |
|---|------|-------|----------|
| 3.1 | `synchronous_commit=on` | `postgres-db.yaml` | A commit is acknowledged after its WAL is flushed (REL-04). `off` would trade up to ~600 ms of acknowledged bookings for lower commit latency; measure first (`reports/PERF_DEEP_DIVE_2026-10.md` §5.4). |
| 3.2 | Compression and `Cache-Control` | frontend repo `nginx.conf` | Brotli and gzip (precompressed sidecars served statically), `Cache-Control: public, immutable, max-age=15552000` on hashed bundles, `no-cache` on HTML. Cloudflare caches the bundles (`cf-cache-status: HIT`, checked 2026-10-30); Smart Tiered Cache would remove the first per-location fetch (NET-01). |
| 3.3 | HTTP/2 to the backend | `backend.yaml` Service, `backend-waf.yaml` | Not available: the app dropped `server.http2.enabled` (2026-11), so the backend speaks HTTP/1.1 only and its Service no longer declares `appProtocol: kubernetes.io/h2c`. Nothing used it anyway: the Gateway routes to the WAFs (`gatewayAPI.enableAppProtocol` off) and the backend WAF pins its upstream to HTTP/1.1 (`reports/NETWORK_REVIEW_2026-10.md` §2.7). |
| 3.4 | GC logging, `MaxGCPauseMillis=100` | `backend.yaml` | Rotated `-Xlog:gc*` to `/var/log/taskflow`. |
| 3.5 | Single backend replica | `backend.yaml` | Local SSE state and the connection budget are not multi-replica safe; PDBs keep drains from deadlocking. |
| 3.6 | `random_page_cost=1.1` | `postgres-db.yaml` | Assumes SSD; revisit if the database moves to spinning disk. |

---

## 4. Monitoring stack

- **No duplicate scrapes:** the stack's own CoreDNS scrape is off (`coreDns.enabled: false`;
  the custom `coredns` VMServiceScrape covers the pods), and the `loki` VMServiceScrape skips
  the chart's headless Service.
- **Cardinality:** `monitoring/platform/release.yaml` drops ~81k duplicate control-plane
  series from the kubelet scrape, `kubelet_.+` from the apiserver scrape and ~58k unused API
  server histogram buckets (PERF-12).
- **K3s metrics at source:** Enabled the nine `disabled-metrics` exclusions on the running
  node on 2026-12-18. The earlier post-boot baseline was ~11.7 MB per response; the
  post-change spot check was ~5.7 MB on both endpoints as the registry warmed up. All nine
  families were absent and both targets recovered after restart. Response size varies
  with uptime.
- **Kubelet probes:** Drop unused probe duration buckets while keeping probe results and
  duration sums and counts. A spot check kept 313 of 1,549 samples per `/metrics/probes`
  scrape.
- **Platform logs:** Proxmox CSI runs at verbosity `2`. Alloy filters routine Loki
  table-maintenance INFO lines while retaining warnings, errors, query and flush diagnostics.
- **API server p99:** The dashboard uses one-minute recording rules over five-minute SLI
  windows so long queries read the recorded percentiles instead of scanning raw buckets.
- **24-hour follow-up (pending):** Compare K3s scrape sizes, vmagent and VMSingle CPU, and
  CSI/Loki log volume to the pre-change baseline once a full day of data is available.
- **Scrape intervals:** the vmagent default is 30s (the chart's 20s applied only to the bundled
  jobs that set none); the Grafana datasource sets `timeInterval: 30s`; the Postgres and Redis
  exporters scrape every 60s.
- **No CPU limits** on Loki and VMSingle, so split Loki queries run in parallel and VMSingle
  merges are never throttled; memory limits protect the node.
- **Loki:** monolithic, no nginx gateway (clients use the Service on 3100), no rules sidecar,
  an in-process 100 MB results cache, and ingestion limits of 8 MB/s with a 16 MB burst (the
  4/6 MB default made the 15 MB per-stream burst unreachable).
- **Loki instant-query cache:** stats, tables and bar gauges over `[$__range]` are instant
  queries, which `cache_results` does not cover. `cache_instant_metric_results` with
  `instant_metric_query_split_align` caches their hourly splits (own 50 MB embedded cache), so
  Blocked Sources (8 such queries over 24h, every minute) and Rate Limits (9 over 6h, every
  5 minutes) no longer re-scan the whole range on each refresh. Rate Limits also opens with
  its *Client and request tables* row (eight Loki scans) collapsed. The WAF paranoia-level
  bar gauge's zero fallback spans the selected range (it was 5 minutes, which kept Loki from
  splitting and caching the whole query); Hubble opens with its *HTTP* and *DNS* rows collapsed
  and Falco refreshes every minute.
- **Dashboards read Alloy-derived counters** for the WAF and Rate Limits overviews instead of
  scanning Loki: data read per open at 6h fell from 949 to 89 MB and from 2,108 to 516 MB.
- **Kyverno** runs only the admission and reports controllers (PERF-11).
- **Not changed on purpose:** Grafana 13.3's recurring `search-manifest-watcher` warning comes
  from optional app-manifest discovery, not from dashboard provisioning; do not enable the
  experimental `appplugins.loadAppManifest` or change storage/search modes to silence it.
  Flux controllers keep their 1-CPU limits: throttling measured on 2026-11-03 was a fraction
  of a second per 30 minutes with no reconcile backlog.

---

## 5. Memory requests (measured 2026-11-03)

Requests were set from 14 days of VictoriaMetrics data; limits and JVM/Go memory budgets were
not changed.

| Workload | Request | Evidence |
|---|---|---|
| Backend | 768Mi, limit 1280Mi (1Gi / 2Gi until 2026-12-21; 1536Mi before 2026-12-19, 2048Mi before 2026-11-03) | Working-set peak ~588Mi; summed JVM heap peak ~221Mi; cgroup peak since start ~938Mi. 1536Mi covered the pre-touched heap, removed 2026-12-19 (§1). Load test (taskflow-enterprise BENCHMARKS.md §98): RSS 480-540 MiB at up to 2,150 req/s |
| Grafana | 384Mi (was 256Mi) | Working-set peak ~489Mi on 13.3; limit 768Mi (1Gi until 2026-12-19) with `goMemLimit.factor: 0.8` (614MiB); dashboards sidecar 112Mi request / 160Mi limit (128Mi / 256Mi before) against a 96Mi peak |
| VMSingle | 768Mi (was 512Mi) | p95 ~791Mi; peak ~897Mi |
| Cilium agent | 384Mi (was 256Mi) | p95 ~428Mi; peak ~548Mi |
| Trivy operator | 320Mi (was 256Mi) | p95 ~270Mi; peak ~350Mi |
| Kyverno admission | 192Mi (was 256Mi) | Peak ~163Mi |
| Frontend | 16Mi (was 32Mi, 128Mi before 2026-11-03); limit 64Mi (was 256Mi) since 2026-12-19 | Peak ~11Mi |

Query (substitute namespace and container):

```promql
max(max_over_time(container_memory_working_set_bytes{namespace="taskflow",container="backend"}[14d])) / 1048576
```

For JVM heap, sum the pools per pod before taking the maximum:

```promql
max(max_over_time((sum by (pod) (
  max by (pod, id) (jvm_memory_used_bytes{namespace="taskflow",area="heap"})
))[14d:30s])) / 1048576
```

Limits of this evidence: the window had telemetry gaps around 2026-10-30 to 11-01 and very
light traffic (~0.15 requests/s), sampled metrics miss short spikes, and working set is not
total cgroup memory. Re-measure before lowering a limit.
