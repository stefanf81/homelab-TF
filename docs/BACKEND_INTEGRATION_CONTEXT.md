# Backend Integration Context (for the Spring Boot repo)

This document is **hand-off context for an AI (or engineer) working on the TaskFlow
Spring Boot backend source repository** (`taskflow-enterprise`, published as the
`ghcr.io/stefanf81/taskflow-backend` image). It explains what the
*infrastructure* side (this `homelab-TF` repo) already assumes about the backend and
the monitoring integration that the backend must preserve.

Read `docs/ARCHITECTURE.md` first for the full platform picture. This file is the
backend-specific slice.

---

## 0. TL;DR — what the backend owes the infra

1. **Keep `micrometer-registry-prometheus` and Actuator** in the backend build.
2. **Keep `/actuator/prometheus` exposed** (`management.endpoints.web.exposure.include`).
3. **Let VictoriaMetrics scrape it unauthenticated** — Spring Security permits only
   `GET /actuator/prometheus`; Cilium NetworkPolicy (`allow-vmagent-to-backend`) limits
   access strictly to the `vmagent` pod in `monitoring` (never Grafana/Loki/Alloy).
4. **Do not fight the container contract** — run as non-root UID `10001`, read-only
   root FS (only `/tmp` and `/var/log/taskflow` for GC logs/heap dumps writable), and
   preserve the JVM flags supplied by the deployment's `JAVA_TOOL_OPTIONS`.

VictoriaMetrics, Grafana, the VMServiceScrape, exporters, and the performance dashboard are
already wired in the infra repo.

---

## 1. The deployment contract (already enforced — don't break it)

Defined in `gitops/apps/taskflow/backend.yaml`:

| Concern | Expectation | Why it matters to you |
|---------|-------------|----------------------|
| Image | `ghcr.io/stefanf81/taskflow-backend:latest`, digest-pinned by Flux | Push `:latest`; Flux rewrites to `@sha256:`. No manifest change needed for a deploy. |
| Listening port | **8080** (ContainerPort `http`) | The backend WAF routes `/api` → `backend:8080`, and the VMServiceScrape targets the same Service. Don't change. |
| Liveness/readiness | `GET /actuator/health/liveness` and `/actuator/health/readiness` on 8080 | Probes already use these. Actuator health must stay enabled. |
| Security context | `runAsNonRoot: true`, `UID/GID 10001`, `readOnlyRootFilesystem: true`, `capabilities.drop: [ALL]` | The image **must** run as 10001 with no writes to the image layer. Only `/tmp` and `/var/log/taskflow` (2Gi `emptyDir` for GC logs and OOM heap dumps) are writable. Log application output to **stdout/stderr**. |
| Env (config & secrets) | `backend-config` ConfigMap, every key exported via `envFrom` (`SPRING_PROFILES_ACTIVE=prod`, `APP_CORS_ALLOWED_ORIGINS`, `APP_TRUSTED_PROXY_REGEX`, `SERVER_TOMCAT_REMOTEIP_REMOTEIPHEADER=x-real-ip`, `APP_SHOP_TIME_ZONE`, Tomcat keep-alive/connection timeouts) + Secrets (`SPRING_SECURITY_PASSWORD`, `SPRING_DATASOURCE_USERNAME`/`SPRING_DATASOURCE_PASSWORD` (`taskflow_app`, DML only), `SPRING_FLYWAY_USER`/`SPRING_FLYWAY_PASSWORD` (`taskflow_migrator`, schema owner; see `docs/SEC03_DB_ROLES.md`), `SPRING_DATA_REDIS_PASSWORD`, `APP_RSA_PRIVATE_KEY`, `APP_RSA_PUBLIC_KEY`) | Don't hard-code these; `APP_TRUSTED_PROXY_REGEX` is mandatory in `prod` (startup aborts without it). |
| JVM heap & runtime | Owned by the deployment's `JAVA_TOOL_OPTIONS`: `-XX:ActiveProcessorCount=2 -XX:MaxRAMPercentage=50.0 -XX:G1PeriodicGCInterval=300000` → heap grows on demand up to 640MiB at the 1280Mi limit and is uncommitted after 5 idle minutes, `MALLOC_ARENA_MAX=2`, memory request 768Mi, Burstable QoS (no CPU limit) | Preserve `MaxRAMPercentage=50.0`, `MaxDirectMemorySize=256m`, and `MaxMetaspaceSize=256m`; do not re-add `AlwaysPreTouch`/`InitialRAMPercentage` (they keep the whole heap resident); never add `-Xshare:*` (conflicts with the image's `-XX:AOTCache`). |
| Graceful shutdown | 45s termination grace | Configure `server.shutdown=graceful` so in-flight requests drain on rollout. |

The backend **already** sends traces to Jaeger (OTLP `jaeger:4317`/`4318`) — that
integration is infra-complete; nothing to do there unless you change the tracing lib.

---

## 2. Prometheus metrics contract

### 2.1 Build dependencies

```gradle
// Both dependencies are already declared in the backend build.
implementation 'org.springframework.boot:spring-boot-starter-actuator'
implementation 'io.micrometer:micrometer-registry-prometheus'
```

### 2.2 Application properties (prod profile)

```properties
# Expose the Prometheus scrape endpoint (and keep health/info for probes & ops).
management.endpoints.web.exposure.include=prometheus,health,info
management.endpoint.prometheus.enabled=true
management.endpoint.health.probes.enabled=true
management.health.livenessstate.enabled=true
management.health.readinessstate.enabled=true

# Tag every series with the application name for dashboard filtering.
management.metrics.tags.application=taskflow-backend

# Latency histogram buckets for the p95 panel. The deployment sets these as
# environment variables (gitops/apps/taskflow/backend.yaml), so the properties
# below are optional in the backend repo. Without a range, Micrometer emits 276
# buckets per series; 5ms..10s emits 48.
management.metrics.distribution.percentiles-histogram.http.server.requests=true
management.metrics.distribution.minimum-expected-value.http.server.requests=5ms
management.metrics.distribution.maximum-expected-value.http.server.requests=10s
```

After this, `GET /actuator/prometheus` returns the OpenMetrics text format.

### 2.3 Spring Security — let VictoriaMetrics in

The scrape comes from **in-cluster** VictoriaMetrics (`vmagent` in namespace `monitoring`) over
**plain HTTP** on port 8080. There is **no mTLS and no auth** in front of the
scrape. You must permit the endpoint unauthenticated, otherwise `vmagent` records
the target as down / 401 and you get no series.

```java
@Configuration
@EnableWebSecurity
public class SecurityConfig {
    @Bean
    public SecurityFilterChain filterChain(HttpSecurity http) throws Exception {
        http
            .authorizeHttpRequests(auth -> auth
                .requestMatchers("/actuator/health/**").permitAll()
                .requestMatchers(HttpMethod.GET, "/actuator/prometheus").permitAll()
                .requestMatchers("/actuator/**").hasRole("ADMIN")
                .anyRequest().authenticated()
            )
            // ... rest of your config
        ;
        return http.build();
    }
}
```

> **Gotcha:** If you rely on a global `authenticated()` default or a CSRF policy that
> covers Actuator, the scrape (a plain `GET`, no session) will be rejected.
> The probe endpoints already have to be open for the existing liveness/readiness
> checks, so treat `/actuator/prometheus` the same way.

### 2.4 Scrape wiring

The VMServiceScrape is **already defined** in the infra repo at
`gitops/monitoring/app/vmservicescrapes.yaml` and looks like:

```yaml
- port: http
  path: /actuator/prometheus
  interval: 30s
  scheme: http
selector: { matchLabels: { app: taskflow-backend } }   # matches the backend Service
```

The backend Service exposes the matching named `http` port. The `allow-vmagent-to-backend`
CiliumNetworkPolicy permits port 8080 strictly from the `vmagent` pod in `monitoring` (excluding
Grafana, Loki, Alloy, and other monitoring pods) while the public Gateway has no route to the
backend's Actuator paths. (If a future backend release moves Actuator onto a dedicated
`management.server.port`, retrain the image's Java 25 `-XX:AOTCache` and verify `SecurityFilterChain`
on that child management context first.)

---

## 3. How to verify locally before pushing

```bash
# Build & run with the prod-like profile
SPRING_PROFILES_ACTIVE=prod ./gradlew bootRun
curl -s localhost:8080/actuator/prometheus | head
# Expect a stream of `# TYPE` / `jvm_*` / `http_server_requests_*` lines, not 404/401.
```

If that curl returns metrics, verify the output includes `jvm_memory_used_bytes`,
`http_server_requests_seconds`, and `hikaricp_connections_active` before deployment.

---

## 4. Things NOT to do

- **Don't change the listening port from 8080** — the backend WAF's upstream
  (`backend-waf.yaml`), the `backend` Service and probes, and the Cilium policies
  `allow-backend-waf-to-backend` /
  `allow-vmagent-to-backend` (and therefore the VMServiceScrape) all assume 8080.
- **Don't connect to Redis without authenticating as the `taskflow` user** — Redis runs with ACL users and the `default` user is off. The deployment sets `SPRING_DATA_REDIS_USERNAME=taskflow` and injects that user's password from the SOPS secret under `SPRING_DATA_REDIS_PASSWORD`.
- **Don't send a Redis command the `taskflow` user is not allowed** — the user may run only the commands the backend sends today (`HELLO AUTH CLIENT|SETINFO CLIENT|SETNAME PING INFO GET SET DEL INCR PTTL PEXPIRE SCAN EVAL EVALSHA PUBLISH SUBSCRIBE UNSUBSCRIBE`, channels `taskflow:*`; see `write-acl` in `gitops/apps/taskflow/redis.yaml`). A refused command is not an error for the backend: it falls back to per-JVM state and logs "Redis unavailable". Before using a new command (or a Spring Data Redis/Lettuce upgrade that sends one), add it to that list in the same change.
- **Don't add a `/metrics` path** — Spring Boot Actuator's Prometheus endpoint is
  `/actuator/prometheus` by default; the VMServiceScrape targets exactly that.
- **Don't require auth on `/actuator/prometheus`** (see 2.3).
- **Don't write to the filesystem** outside `/tmp` (application temp files; `/var/log/taskflow` is reserved for JVM GC logs and OOM heap dumps) — the container root FS is read-only.
- **Don't remove or override the deployment's JVM sizing flags** — the deployment
  owns `MaxRAMPercentage=50.0`, `G1PeriodicGCInterval=300000`, `ActiveProcessorCount=2`,
  `MaxDirectMemorySize=256m`, and `MaxMetaspaceSize=256m` in `JAVA_TOOL_OPTIONS` (plus `MALLOC_ARENA_MAX=2`).

---

## 5. Where things live on the infra side (for reference)

| File | What |
|------|------|
| `gitops/apps/taskflow/backend.yaml` | Deployment + Service (port 8080, probes, securityContext, JVM env) |
| `gitops/apps/taskflow/configmap.yaml` | `SPRING_PROFILES_ACTIVE=prod`, CORS origins, `APP_TRUSTED_PROXY_REGEX`, `SERVER_TOMCAT_REMOTEIP_REMOTEIPHEADER` |
| `gitops/monitoring/app/vmservicescrapes.yaml` | The `taskflow-backend` VMServiceScrape |
| `gitops/monitoring/platform/release.yaml` | victoria-metrics-k8s-stack (VictoriaMetrics + Grafana) |
| `docs/ARCHITECTURE.md` §5.10 | How to reach Grafana (via the public Gateway) and VictoriaMetrics (via `kubectl port-forward`) |
