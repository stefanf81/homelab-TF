# GitOps Layout

This directory contains the Git repository tree reconciled by Flux (`https://github.com/stefanf81/homelab-TF.git`).
Flux itself is managed declaratively by the Flux Operator via `infrastructure/flux-instance/flux-instance.yaml`;
see `./FLUX_BOOTSTRAP.md` for fresh-cluster bring-up (`make bootstrap-foundation`) and recovery procedures. OpenTofu does not bootstrap Flux.

## Directory Structure & Architecture

```text
gitops/
├── clusters/                   # 1. Cluster entrypoints (The Bootstrap Target)
│   └── taskflow/
├── infrastructure/             # 2. Platform/System services (Helm charts & System configs)
│   ├── controllers/            #   Controllers and CRD providers (Cilium, cert-manager, CoreDNS, Proxmox CSI, Kyverno, Falco, Trivy, Reloader, Flux Operator)
│   ├── flux-instance/          #   FluxInstance managed by the Flux Operator
│   └── configs/
├── platform/                   # 3. Platform workloads with their own Kustomization (need the app tier, SOPS secrets or ordering)
│   ├── policy-reporter/        #   Policy Reporter + UI (dashboard at kyverno.<domain>)
│   ├── hubble-ui/              #   Hubble UI behind oauth2-proxy
│   ├── renovate/               #   Renovate operator and job
│   └── abuseipdb/              #   AbuseIPDB synchronizer (IP reputation -> Cilium + Cloudflare)
├── apps/                       # 4. User-facing applications (TaskFlow frontend, backend, database)
│   ├── taskflow/
│   └── kyverno-policies/       #   CEL ValidatingPolicies (Deny) + TaskFlow ImageValidatingPolicies, fail-open; reconciled by kyverno-policies Kustomization
├── monitoring/                 # 5. VictoriaMetrics, Grafana, Loki, Alloy, and dashboards
│   ├── platform/               #   VictoriaMetrics stack, Grafana, routes, grafana secrets
│   ├── app/                    #   App scrapes + 7 Grafana dashboards (TaskFlow Performance, AbuseIPDB Security, Blocked Sources, cert-manager, Kyverno, Cilium Agent, Hubble Flows)
│   └── logging/                #   Loki, Alloy (TaskFlow app/WAF logs + derived WAF metrics, abuseipdb-sync logs, 12 platform namespaces, Hubble flow export) + 6 dashboards (WAF, Access Logs, Rate Limits, Falco, Trivy, Logging pipeline)
├── RENOVATE.md                  #   Dependency-update bot activation and operation
├── README.md                   # GitOps directory overview
└── FLUX_BOOTSTRAP.md    # Instructions for remote Git & Flux CD integration
```

Only what Flux applies lives here. Image sources are in the top-level `images/`, the
monitoring validators in `tests/monitoring/`.

**Cluster variables.** `clusters/taskflow/cluster-vars.yaml` holds `DOMAIN`, `GATEWAY_IP`, `NODE_IP`, `LAN_CIDR` and the `LB_POOL_START`/`LB_POOL_STOP` range. Kustomizations that render them (`infra-controllers`, `infra-configs`, `taskflow-app`, `monitoring`, `policy-reporter`, `hubble-ui`, `abuseipdb`) declare `postBuild.substituteFrom: cluster-vars`; manifests use `${DOMAIN}`, `${NODE_IP}` and so on. Write a literal `${...}` as `$${...}`. `scripts/validate-gitops.sh` emulates the substitution and fails if a path uses a variable without the `postBuild` block.

### 1. `clusters/` (The Entrypoint & Orchestration Layer)
This is where your Flux CD controllers start scanning. The `FluxInstance`'s `spec.sync.path` points Flux at a subfolder inside `clusters/` (`./gitops/clusters/taskflow`).

* **Role:** Orchestrates the deployment order using **Kustomization dependency graphs** (`dependsOn`). It ensures platform infrastructure is fully running before application code attempts to deploy.
* **How it works:**
  1. Flux reads `clusters/taskflow/infra-controllers.yaml` and deploys the CRDs and operators (Gateway API CRDs, Cilium, CoreDNS, cert-manager, Proxmox CSI, Kyverno).
  2. Once those are healthy, Flux reads `clusters/taskflow/infra-configs.yaml` to deploy configurations (Cilium IP pool and L2 policy, `GatewayClass`, ClusterIssuers, `PriorityClass`).
  3. Then Flux reads `clusters/taskflow/taskflow.yaml` to deploy your TaskFlow application, guaranteeing the database persistent volumes (Proxmox CSI) and IP allocations (Cilium L2 announcements) are ready to consume.
  4. The rest hangs off this chain: `falco`, `trivy-operator`, `abuseipdb`, `kyverno-policies` and `renovate` (→ `renovate-job`) need only `infra-controllers`; `monitoring` (→ `monitoring-app`), `policy-reporter` (also after `trivy-operator`) and `hubble-ui` need `taskflow-app` to have applied once (`readyExpr`), `reloader` needs `taskflow-app` and `abuseipdb` applied, and `monitoring-logging` comes last (after `monitoring` and every namespace Alloy tails). `flux-operator` → `flux-instance` is a separate chain. Full table: `docs/ARCHITECTURE.md` §4.

### 2. `infrastructure/` (The Platform / Systems Layer)
This layer manages cluster-wide utilities and operators that provide auxiliary services (network, storage, TLS certs) to other workloads in the cluster. It is split into two logical subdirectories to prevent race conditions during deployment:

#### A. `infrastructure/controllers/` (CRD and Operator Deployments)
Contains the system controllers deployed primarily via **HelmReleases** (plus `gateway-api/` static CRDs):
* **`gateway-api/`**: Vendored Gateway API `v1.6.3` standard-channel CRDs and upgrade `ValidatingAdmissionPolicy`.
* **`cilium/`**: Installs Cilium with kube-proxy replacement, Gateway API controller, Hubble, and native L2 announcements (the `CiliumLoadBalancerIPPool` and L2 policy live in `configs/cilium/`).
* **`coredns/`**: Replaces k3s's disabled packaged addon with a GitOps-managed CoreDNS release (`10.43.0.10`, hairpin NAT `hosts` overrides).
* **`proxmox-csi/`**: Installs the Proxmox CSI driver to dynamically provision virtual disk storage on Proxmox VE (`proxmox-csi` default and `proxmox-csi-db` for PostgreSQL).
* **`cert-manager/`**: Handles automated provisioning of Let's Encrypt TLS certificates via Gateway API HTTP-01.
* **`kyverno/`**: Installs the Kyverno policy engine (`admissionController` + `reportsController`; the idle `backgroundController` and `cleanupController` are disabled). Enforces CEL `ValidatingPolicy` and `ImageValidatingPolicy` CRs (`policies.kyverno.io/v1`). CRDs are owned by the chart (`crds.install: true`); the Flux `HelmRelease` uses `install.crds: Skip` to avoid CRD ownership conflicts.
* **`falco/`**: Installs Falco runtime security as a DaemonSet with the `modern_ebpf` driver and single-replica Falcosidekick writing native Kubernetes `PolicyReport`s. Exposes Prometheus metrics on port 8765. Reconciled by its own `falco` Kustomization (`dependsOn: infra-controllers`).
* **`trivy-operator/`**: Installs the Trivy vulnerability/config-audit/RBAC/infra/secret/compliance scanner operator (`targetNamespaces: "taskflow,abuseipdb,trivy-system"`: the application namespaces plus Trivy's own). Reconciled by its own `trivy-operator` Kustomization (`dependsOn: infra-controllers`).
* **`reloader/`**: Stakater Reloader in namespace-scoped mode (`taskflow`, `abuseipdb`), rolling annotated Deployments on ConfigMap/Secret updates. Reconciled by `reloader` (`dependsOn: taskflow-app, abuseipdb`).
* **`flux-operator/`**: Manages the Flux Operator `HelmRelease` (`flux-operator` Kustomization -> `flux-instance` Kustomization).

*(Workloads that depend on the Gateway, SOPS secrets, or app-tier ordering — **`policy-reporter/`**, **`hubble-ui/`**, **`abuseipdb/`**, and **`renovate/`** — live under `gitops/platform/` with dedicated cluster Kustomizations.)*

#### B. `infrastructure/configs/` (Controller Instances)
Contains the custom configurations and Custom Resources (CRs) consumed by the controllers installed above:
* **`gatewayclass.yaml`**: `GatewayClass/cilium`.
* **`priorityclasses.yaml`**: `PriorityClass/taskflow-critical` (`preemptionPolicy: Never`) for the TaskFlow request path and data stores.
* **`letsencrypt-http01-issuers.yaml`**: Staging and production Let's Encrypt HTTP-01 `ClusterIssuer`s attached to `taskflow-gateway`.
* **`cilium/ippool.yaml`**: Configures the LoadBalancer IP pool (`192.168.50.200 - 192.168.50.250`).
* **`cilium/l2announcement-policy.yaml`**: Advertises LoadBalancer IPs locally via Layer 2 (ARP) using `CiliumL2AnnouncementPolicy`.
* **`cilium/abuseipdb-ingress-deny.yaml`**: `CiliumClusterwideNetworkPolicy` that denies sources from runtime-managed `CiliumCIDRGroup/abuseipdb` at `reserved:ingress` for direct-to-origin traffic.
* **`cilium/controller-namespaces-isolation.yaml`**: Ingress default-deny for `kyverno`, `cert-manager` and `csi-proxmox` (webhooks from the API server, metrics from vmagent, probes from the node). `falco`, `trivy-system` and `reloader` have a `network-policy.yaml` next to their release.
* **`cilium/hubble-isolation.yaml`**: Locks down `hubble-ui` (`:8081`) and `hubble-relay` (`:4245`) in `kube-system` so in-cluster pods cannot bypass `hubble-ui-oauth2-proxy`.

### 3. `platform/` and `monitoring/`
`platform/` holds workloads that need the Gateway, SOPS secrets or the app tier first, each with its own cluster Kustomization: Policy Reporter (`docs/KYVERNO_POLICY_ENGINE.md`), Hubble UI (`docs/HUBBLE_SETUP.md`), the AbuseIPDB synchronizer (`docs/ABUSEIPDB_CILIUM_BLOCKLIST.md`) and Renovate (`RENOVATE.md`). `monitoring/` is split into `platform` (VictoriaMetrics, Grafana), `app` (scrapes and dashboards) and `logging` (Loki, Alloy); see `docs/ARCHITECTURE.md` §5.10 and the `SOURCE.md`/`README.md` files in those directories.

### 4. `apps/` (The Application Layer)
This layer houses user-facing workloads and microservices. Workloads here are kept separate from the infrastructure layer to allow application developers to deploy code without risking platform-level system configuration.

#### `apps/taskflow/`
This folder represents your **TaskFlow** application (Angular 22, Spring Boot 4.1.1, PostgreSQL 19, Redis 8.10, and Jaeger).
* **`backend.yaml`**: Configures the JVM Spring Boot 4.1.1 server with preflight checks (`wait-for-db` init-container) and a heap of up to 640 MiB (`MaxRAMPercentage=50.0` of its 1280Mi cgroup limit) with G1GC tuning (`JAVA_TOOL_OPTIONS`). The deployment owns the JVM sizing flags. The container image uses the mutable `:latest` tag, which Flux pins to its current `sha256` digest via the `# {"$imagepolicy": ...}` marker (see `./FLUX_BOOTSTRAP.md` §6 — the Git source must be writable and the marker must be the *basic* form, not `:digest`).
* **`backend-waf.yaml` / `frontend-waf.yaml`**: Put Caddy + Coraza CRS in front of the backend and frontend Services. The Gateway routes only to these WAF Services.
* **`frontend.yaml`**: Configures the Angular 22 client packaged with Nginx, utilizing custom emptyDirs to secure a `readOnlyRootFilesystem`. Same Flux digest-pin behavior as the backend.
* **`postgres-db.yaml` & `postgres-pvc.yaml`**: PostgreSQL, tuned for its 512Mi limit (settings and rationale in the manifest comments and `docs/ARCHITECTURE.md` §5.4), with `postgres-data` on the `proxmox-csi-db` StorageClass.
* **`redis.yaml`**: The ephemeral cache, rate-limit and token-denylist store (`emptyDir`, `noeviction` under a `maxmemory` cap, as the app requires).
* **`jaeger.yaml`**: Configures Jaeger All-in-One telemetry for OTLP trace collection.
*   **`network-policy.yaml`**: Enforces strict network-level isolation (restricting PostgreSQL ingress to backend and `postgres-exporter`).
*   **`default-deny.yaml`**: Default-deny ingress for the data tier (postgres, redis, jaeger) — flips the allow-by-default baseline so `restrict-*` policies actually enforce.
*   **`namespace-default-deny.yaml`**: Extends default-deny to the **entire** `taskflow` namespace, then selectively re-opens the Cilium Gateway (Envoy -> WAFs), WAF -> app paths, and `vmagent`-only monitoring scrapes.
*   **`backend-pdb.yaml`** & **`frontend-pdb.yaml`**: PodDisruptionBudgets (`maxUnavailable: 1`, `unhealthyPodEvictionPolicy: AlwaysAllow`) so single-node drains/upgrades never deadlock on a single replica.
*   **`certificate.yaml`**: Let's Encrypt ECDSA P-256 TLS certificate for `jokelab.dev`, `www.jokelab.dev`, `grafana.jokelab.dev`, `kyverno.jokelab.dev`, and `hubble.jokelab.dev`.
*   **`http-redirect.yaml`**: HTTP→HTTPS 301 redirect (port 80 → 443) and bare apex `jokelab.dev` → `www.jokelab.dev` redirect.
*   **`cloudflare-ddns.yaml`**: Cloudflare DDNS updater keeping the TaskFlow, Grafana, Policy Reporter, and Hubble host records synced to the public endpoint.
*   **`kustomization.yaml`**: Aggregates all these resources into a single manifest compilation unit for Flux.

## Further reading

- Request path, Gateway routes and per-workload settings: `docs/ARCHITECTURE.md` §5.
- Secrets (`*-secrets.yaml`, `sops`, the `sops-age` key): `docs/SOPS.md`.
- Kyverno policies, Policy Reporter and how to add or enforce a policy: `docs/KYVERNO_POLICY_ENGINE.md`.
- Bring-up and image-automation troubleshooting: `FLUX_BOOTSTRAP.md`.
