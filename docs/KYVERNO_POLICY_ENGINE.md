# Kyverno Policy Engine & Policy Reporter Dashboard (Flux GitOps)

This document describes how the Kyverno policy engine and the Policy Reporter UI are
installed and operated in this repository via Flux CD. It is the companion reference to
the short notes in `gitops/README.md`.

- **Kyverno** — Kubernetes-native policy engine (validate / mutate / generate) driven by
  CEL `ValidatingPolicy` custom resources (`policies.kyverno.io/v1`). Acts as a mutating +
  validating admission webhook. The legacy `ClusterPolicy` type was deprecated in Kyverno 1.19
  and is removed in 1.20; this repo migrated on 2026-10-22.
- **Policy Reporter** — a read-only web dashboard that visualises the `ClusterPolicyReport`
  / `PolicyReport` objects produced by **Kyverno**, **Trivy** (via the
  `trivy-operator-polr-adapter`), and **Falco**. Exposed at `https://kyverno.jokelab.dev`
  (protected by GitHub OAuth).

Both are managed entirely through Git; nothing is applied imperatively.

Kyverno's own controller metrics (policy results, blocked admissions, admission
requests and latency, controller health and resources) are on the Grafana dashboard
**Kyverno** (`/d/kyverno`, Security folder,
`gitops/monitoring/app/dashboards/kyverno.json`). Per-resource violations stay in
Policy Reporter.

How to read it: result and admission counters are created at their first event
and every Kyverno restart starts new series, so the dashboard counts series born
inside the range with `increase_pure()` and series that already existed with
`increase()` (a plain `increase()` drops a first scrape of 10 or more, a plain
`increase_pure()` would count a whole lifetime after a scrape gap). Admission
results include server-side dry runs, so Flux's drift check re-counts a failing
object on every reconcile. CEL policies report under
`kyverno_validating_policy_results_total` (no rule names) and Kyverno 1.20 exports
no info, readiness or change metric for them, so *Active policies* counts the
policies seen by the hourly background scan. Both policies are `Deny`, which
Kyverno evaluates synchronously, so admission latency includes rule cost.
Kyverno's histograms start at a 5 ms bucket, so
quantiles below 5 ms are interpolated; finer buckets need
`metricsConfig.bucketBoundaries` in the Kyverno HelmRelease and a restart of all
controllers at once.

---

## 1. Architecture in this repo (file map)

```
gitops/
├── infrastructure/controllers/
│   └── kyverno/                     # Kyverno controller (reconciled by infra-controllers)
│       ├── namespace.yaml           # kyverno ns + PSA enforce:restricted
│       ├── repository.yaml          # OCIRepository kyverno @ oci://ghcr.io/kyverno/charts/kyverno
│       ├── release.yaml             # HelmRelease kyverno v3.10.0, admission + reports controllers, crds: Skip
│       └── kustomization.yaml
├── platform/
│   └── policy-reporter/             # Policy Reporter + UI (its OWN cluster Kustomization)
│       ├── namespace.yaml                # policy-reporter ns + PSA enforce:restricted
│       ├── repository.yaml               # OCIRepository policy-reporter @ oci://ghcr.io/kyverno/charts/policy-reporter
│       ├── trivy-adapter-repository.yaml # OCIRepository trivy-operator-polr-adapter @ oci://ghcr.io/fjogeleit/charts/trivy-operator-polr-adapter
│       ├── policy-reporter-secrets.yaml  # (legacy) SOPS OAuth secret, unused after the oauth2-proxy migration
│       ├── policy-reporter-ui-oauth-secrets.yaml # SOPS OAuth credentials for oauth2-proxy (client-id/client-secret/cookie-secret)
│       ├── oauth2-proxy-repository.yaml  # OCIRepository oauth2-proxy @ oci://ghcr.io/oauth2-proxy/charts/oauth2-proxy
│       ├── oauth2-proxy-release.yaml     # HelmRelease policy-reporter-ui-oauth2-proxy (chart 10.7.4, github_users allow-list, __Host-o2p-kyverno cookie)
│       ├── oauth2-proxy-network-policy.yaml # Namespace default-deny + Gateway -> oauth2-proxy + vmagent scrape
│       ├── release.yaml                  # HelmRelease policy-reporter v3.11.2, ui + plugins, ui.oauth disabled, metrics on, crds: Skip
│       ├── trivy-adapter-release.yaml    # HelmRelease trivy-operator-polr-adapter v0.11.5 (Trivy CRDs -> PolicyReports)
│       ├── route.yaml                    # HTTPRoute -> policy-reporter-ui-oauth2-proxy:80 on taskflow-gateway (:443)
│       └── kustomization.yaml
├── apps/
│   └── kyverno-policies/            # CEL policies (Deny, fail-open)
│       ├── kustomization.yaml
│       ├── require-common-labels.yaml        # ValidatingPolicy
│       ├── disallow-latest-tag.yaml          # ValidatingPolicy
│       ├── verify-taskflow-images.yaml       # ImageValidatingPolicy
│       ├── require-taskflow-image-scan.yaml  # ImageValidatingPolicy
│       └── verify-homelab-images.yaml        # ImageValidatingPolicy
└── clusters/taskflow/
    ├── infra-controllers.yaml       # reconciles infrastructure/controllers (incl. kyverno)
    ├── kyverno-policies.yaml        # reconciles apps/kyverno-policies (dependsOn infra-controllers)
    └── policy-reporter.yaml         # reconciles platform/policy-reporter
                                     #   (dependsOn infra-controllers + taskflow-app + trivy-operator)
```

> **Note on placement:** `policy-reporter/` lives under `gitops/platform/policy-reporter/`
> and is reconciled by its own `policy-reporter` Kustomization so it can
> `dependsOn: [infra-controllers, taskflow-app, trivy-operator]` — see §3.

---

## 2. Reconciliation order

```
GitRepository (flux-system)
  └─ infra-controllers  ──────────────►  kyverno HelmRelease  (+ Kyverno CRDs)
        └─ kyverno-policies  ──────────►  ValidatingPolicy objects (CRDs now exist)
  └─ infra-configs
  └─ taskflow-app  ───────────────────►  Cilium Gateway + cert + taskflow workloads
        └─ policy-reporter  ───────────►  Policy Reporter + UI + HTTPRoute (Gateway now exists)
```

- `kyverno-policies` `dependsOn: infra-controllers` so the `ValidatingPolicy` CRD exists before
  policies are applied (avoids `no matches for kind "ValidatingPolicy"`).
- `policy-reporter` `dependsOn: [infra-controllers, taskflow-app, trivy-operator]` so Kyverno's
  PolicyReport CRDs, Trivy's report CRDs, and the Gateway all exist before the dashboard,
  adapter, and route are reconciled. The `taskflow-app` entry uses a `readyExpr` (non-empty
  inventory): the app only has to have applied once, not be Ready.

---

## 3. Why Policy Reporter gets its own Kustomization

`infra-controllers` uses `wait: true`. If the `policy-reporter` HTTPRoute were nested inside
it, Flux would wait for that route to become **Programmed** — but the Gateway is created later
by `taskflow-app`. The route would never program during that sync, `wait` would time out, and
`infra-controllers` (and therefore `kyverno`, the apps, etc.) could stall.

Giving Policy Reporter its own Kustomization that `dependsOn: taskflow-app` guarantees the
Gateway exists first, so the route programs immediately and `wait` succeeds.

---

## 4. Kyverno controller details

### Chart & version
- Chart: `kyverno` from `oci://ghcr.io/kyverno/charts/kyverno` (OCIRepository + HelmRelease `chartRef`)
- Pinned: **3.10.0** (ships Kyverno **v1.20.0**). Kyverno 1.20 supports k8s 1.34-1.37 (the
  provisioned cluster is configured for k3s `v1.37.2+k3s1`).
- Upgrade gate: from 3.10 the chart refuses to install or upgrade while any legacy
  `kyverno.io` policy (`ClusterPolicy`, `Policy`, `CleanupPolicy`, `ClusterCleanupPolicy`,
  `PolicyException`) exists, via a render-time `lookup` and a pre-upgrade hook Job. Do not
  set `disableHooks` on the HelmRelease. Check before upgrading:
  `kubectl get clusterpolicies.kyverno.io,policies.kyverno.io,cleanuppolicies.kyverno.io,clustercleanuppolicies.kyverno.io,policyexceptions.kyverno.io -A`
- Every policy sets `failurePolicy: Ignore`; since 1.20 that also admits a request when
  CEL evaluation hits a runtime error.

### CRD handling — important gotcha
Chart **v3** ships its CRDs as **templated resources** controlled by the `crds.install: true`
value (the default). They are owned by the Helm release.

Do **NOT** set `install.crds: CreateReplace` on the Flux `HelmRelease` (as many older blog
posts suggest). That tells Flux to also install CRDs from the chart's `crds/` directory, which
conflicts with the Kyverno-owned templated CRDs and fails with:

```
... cannot be imported into the current release: invalid ownership metadata;
annotation validation error: key "meta.helm.sh/release-name" must equal "kyverno"
```

Correct config (what is deployed):
```yaml
spec:
  install:
    createNamespace: true
    crds: Skip          # Kyverno owns its CRDs via crds.install: true (values)
  upgrade:
    crds: Skip
  values:
    crds:
      install: true     # Kyverno-managed, properly owned by the release
```

### Namespace exclusions
Two layers keep the platform out of policy evaluation:

- **Global resource filters.** The chart's default `resourceFilters` already skip `kube-system`,
  `kube-public`, `kube-node-lease` and `kyverno`; `config.resourceFiltersIncludeNamespaces` adds
  `flux-system` and `cert-manager`. (Do not use `resourceFiltersExcludeNamespaces`: despite the
  name it *removes* a namespace from the default filters.)
- **Per policy.** Each `ValidatingPolicy` also states its scope in
  `matchConstraints.namespaceSelector`, so the policy file alone shows where it applies.
  Cilium runs in `kube-system`; there is no `cilium` namespace.

### Resources (minimal / single-replica, homelab)
Two controllers run, 1 replica each:
- `admissionController` — requests 192Mi / limits 512Mi
- `reportsController` — requests 128Mi / limits 256Mi (also runs the hourly background scans)

`backgroundController` and `cleanupController` are disabled (2026-11-11): both are optional, and
this cluster has only `ValidatingPolicy` objects. Set `enabled: true` in
`gitops/infrastructure/controllers/kyverno/release.yaml` in the same change as the first policy
that needs one:

| Controller | Needed for |
|---|---|
| `backgroundController` | `generate` rules and mutation of existing resources (`GeneratingPolicy`, `MutatingPolicy` with `mutateExisting`) |
| `cleanupController` | `DeletingPolicy` / `CleanupPolicy` and the `cleanup.kyverno.io/ttl` label |

`features.autoUpdateWebhooks.enabled: true` lets Kyverno manage its webhook configurations per
policy; each `ValidatingPolicy` gets a webhook with the policy's own `failurePolicy`.

---

## 5. Policies

Policies live in `gitops/apps/kyverno-policies/`, reconciled by the `kyverno-policies`
Kustomization. Two are CEL `ValidatingPolicy` objects with `validationActions: [Deny]`,
`failurePolicy: Ignore` and background scanning on:

| Policy | Scope | Rule |
|---|---|---|
| `disallow-latest-tag` | Pods in every namespace except `kube-system`, `kyverno`, `flux-system`, `cert-manager`; autogen for Deployments, StatefulSets, DaemonSets, Jobs, CronJobs | Every container, init container and ephemeral container uses an `@sha256` digest or an explicit tag other than `latest`. Untagged images are rejected; `:latest@sha256:…` is allowed because the digest is immutable; a registry port (`host:5000/app`) is not mistaken for a tag. |
| `require-common-labels` | Deployments and StatefulSets in `taskflow` | `app.kubernetes.io/name` and `app.kubernetes.io/part-of` are set. |

Two `ImageValidatingPolicy` objects check the TaskFlow images published by
`stefanf81/taskflow-enterprise` (`.github/workflows/pushdockerimage.yml`). Both match Pods in
`taskflow` (autogen as above), select only `ghcr.io/stefanf81/taskflow-backend` and
`ghcr.io/stefanf81/taskflow-frontend` (not `taskflow-caddy-coraza`, which this repository
builds), and trust exactly one keyless signer:
`https://github.com/stefanf81/taskflow-enterprise/.github/workflows/pushdockerimage.yml@refs/heads/main`
from issuer `https://token.actions.githubusercontent.com`. A run from another branch or
workflow has a different certificate identity and is refused.

| Policy | Mode | Rule |
|---|---|---|
| `verify-taskflow-images` | Deny | A cosign signature whose signed statement carries `scan=passed` (an image published with `skip_scan` is signed `scan=skipped`), and a SLSA build provenance attestation (`https://slsa.dev/provenance/v1`, from `actions/attest`). |
| `require-taskflow-image-scan` | Deny | A Trivy scan report attested as `https://cosign.sigstore.dev/attestation/vuln/v1`, with `predicate.scanner.uri` from `pkg:github/aquasecurity/trivy@`. The publish workflow attests it only for a digest that passed its scan gate, after checking that the report names that digest and lists no vulnerabilities. |

Kyverno reads the signatures and attestations from GHCR (Sigstore bundles under the
`sha256-<digest>` referrers tag, as GHCR has no referrers API) and the Sigstore trust root
from its public TUF CDN; the `kyverno` namespace has no egress policy. Results are cached by
Kyverno's image verify cache. `scripts/check-observability-config.rb` pins the signer
identity, image globs and attestation types, so widening any of them fails CI.

A third `ImageValidatingPolicy`, `verify-homelab-images`, checks the images this repository
builds: `ghcr.io/stefanf81/taskflow-caddy-coraza` (both WAFs, `taskflow`) and
`ghcr.io/stefanf81/abuseipdb-sync` (`abuseipdb`). Both build workflows publish through the
reusable workflow `.github/workflows/publish-image.yaml` (push by digest, Trivy on that digest
in a job that can only pull, then sign, attest, verify and tag in the only job that can sign).
The certificate of a reusable workflow names the reusable workflow, so the one trusted signer
is `https://github.com/stefanf81/homelab-TF/.github/workflows/publish-image.yaml@refs/heads/main`.
It requires the cosign signature with `scan=passed`, the SLSA provenance and the Trivy scan
attestation, the same three as the TaskFlow policies together. It is in `Deny` since both
Deployments pin revisions published by that workflow (WAF `r17`, `abuseipdb-sync` `0.3.5-r12`),
whose digests were checked to carry all three; the earlier digests are unsigned. `taskflow-caddy-coraza` is a private GHCR package and Kyverno
does not use the Pods' `imagePullSecrets`: the policy reads `kyverno/ghcr-pull-secret`, a
hand-made copy of `taskflow/ghcr-pull-secret` (`gitops/FLUX_BOOTSTRAP.md` §3). Without it the
WAF image cannot be verified, which under `Deny` refuses new WAF Pods. The config
check also asserts that both build workflows and `publish-canary.yaml` call `publish-image.yaml`
locally and that only its `promote` job holds `id-token: write`. `publish-canary.yaml` runs the
whole chain on `main` whenever `publish-image.yaml` or the Trivy installer changes, publishing
`ghcr.io/stefanf81/publish-canary`, which no policy or Deployment names. Its `prune` job then
deletes canary package versions older than 14 days, never those of the image `latest` names, and
verifies that image's signature and attestations again afterwards.

Design choices:

- **Fail open.** Kyverno runs one admission replica and there is no alerting, so with
  `failurePolicy: Fail` a crash-looping Kyverno would block every new Pod in scope. These are
  hygiene rules, not a security boundary: while Kyverno is down Pods are admitted unchecked, and
  the hourly background scan reports anything that slipped through. Pod security belongs in Pod
  Security Admission namespace labels, which have no webhook to fail.
- **Image verification is a security boundary.** Unlike the two hygiene rules, fail-open
  means an unverified TaskFlow image runs while Kyverno is down. Both image policies are
  `Deny` with `failurePolicy: Ignore` for now. `Fail` would close that gap with a blast
  radius limited to TaskFlow Pods in `taskflow` (other Pods never reach these policies'
  rules), but with one admission replica and no alerting a crash-looping Kyverno then stops
  TaskFlow Pods from being recreated. The background scan reports unverified images either way.
- **Rolling TaskFlow back to an older image.** The image policies refuse every digest
  published before their checks existed: no signature before 2026-11-21, no scan attestation
  before 2026-11-23 (publish run 45242783629). Set the policy that would refuse it back to
  `[Audit]` first (§8, "Back out"), or re-publish the old commit with the current workflow.
  The same holds for the WAF image (`r13` and older) and `abuseipdb-sync` (`0.3.5-r9` and
  older) under `verify-homelab-images`.
- **Autogen without ReplicaSets.** Validating the controllers makes a bad manifest fail at Flux
  apply time instead of producing a ReplicaSet that cannot create Pods. ReplicaSets are left out
  because the Deployment controller updates old revision-history ReplicaSets, which must not be
  blocked.

### How to add a policy
1. Write a `ValidatingPolicy` or `ImageValidatingPolicy` (`policies.kyverno.io/v1`) in `gitops/apps/kyverno-policies/`,
   starting with `validationActions: [Audit]`, and add it to that folder's `kustomization.yaml`.
2. Check it compiles: `kubectl apply --dry-run=server -k gitops/apps/kyverno-policies`
   (Kyverno's policy webhook rejects invalid CEL).
3. Commit & push, wait for the first background scan (up to 1 h), then check the reports
   (§7) before switching to `Deny` (§8).

Exception support is disabled (`features.policyExceptions.enabled: false`): no exceptions
are deployed. If needed, explicitly enable it, keep `features.policyExceptions.namespace`
scoped to `kyverno`, and use `policies.kyverno.io/v1` `PolicyException` objects referencing
the policy in `spec.policyRefs` and selecting resources with CEL `matchConditions`.
Do not introduce legacy `kyverno.io/v2` exceptions.

Kyverno still reads the legacy APIs (including `kyverno.io/v2 PolicyException`) even with
exception support off: 1.19 through its compatibility controllers, 1.20 through its start-up
legacy-policy inventory. Their deprecation
warnings are an upstream compatibility issue, not evidence of a policy left to migrate.
Keep background scanning and admission checks enabled; do not remove CRDs to work
around them. Alloy's platform pipeline filters only the three exact client-go INFO
deprecation messages for `ClusterPolicy`, `Policy` and legacy `PolicyException` from
Kyverno controller containers in the `kyverno` namespace. Other warnings, errors and
deprecations are retained unchanged, including their ANSI formatting. Drops are counted
under `loki_process_dropped_lines_total` with reason `kyverno_legacy_api_deprecation`.
This is log-noise suppression, not a fix to the API reads: raw `kubectl logs` and
historical Loki records still show these messages. Remove the filter once the upstream
compatibility reads no longer occur.

---

## 6. Policy Reporter + UI

### Install
- Chart: `policy-reporter` from `oci://ghcr.io/kyverno/charts/policy-reporter`
- Pinned: **3.11.2** (ships Policy Reporter + UI app **3.11.2**)
- Values: `ui.enabled: true` (UI subchart, service `policy-reporter-ui:8080`),
  `plugin.kyverno.enabled: true` + `plugin.trivy.enabled: true` (enrich the UI with
  policy descriptions/YAML and Trivy vulnerability details), `ui.oauth.enabled: false`
  (fronted by `oauth2-proxy`, see below), `ui.sources` (six Trivy sources, see below),
  `install.crds: Skip`.

### Trivy Plugin & Adapter
Two components surface Trivy results in the UI:

1. **`plugin.trivy.enabled: true`** — the Policy Reporter **Trivy plugin** (its own
   Deployment) enriches the UI with vulnerability details. It does not produce reports or
   metrics: Policy Reporter's `policy_report_result` metrics (`metrics.mode: custom`, labels
   `namespace`, `policy`, `status`, `severity`, `source`; `pass`/`skip` not exported; no
   dashboard reads them yet) are derived from the PolicyReports, so Trivy findings reach
   them through the adapter below.
2. **`trivy-operator-polr-adapter`** (HelmRelease `trivy-operator-polr-adapter` v0.11.5,
   chart from `oci://ghcr.io/fjogeleit/charts/trivy-operator-polr-adapter`) — converts the
   Trivy CRDs into vanilla `wgpolicyk8s.io/v1alpha2` `PolicyReport` /
   `ClusterPolicyReport` objects, so they are visible directly in the UI's **report
   list**. Eight adapters are enabled (vulnerability, config-audit, RBAC, exposed-secret,
   compliance, infra-assessment, and the cluster infra-assessment and cluster vulnerability
   variants).
   
> **Why both?** The UI report list reads `wgpolicyk8s.io` reports. Trivy does **not**
> write those natively — hence the adapter. Without the adapter the report list and the
> `policy_report_result` metrics stay Kyverno/Falco-only; without the plugin the UI loses
> the extra vulnerability details. See `docs/TRIVY_SECURITY_SCANNING.md` §6 for what each
> Trivy report type maps to.

> **Compliance detail caveat:** the adapter's compliance adapter requires the Trivy
> operator to emit **detailed** compliance reports. The HelmRelease is configured with
> `compliance.reportType: all` (detailed) — if that is switched back to `summary`, no
> `ClusterComplianceReport`-derived PolicyReports will be created (the summary reports do
> not carry per-check results).

Policy Reporter reads the `wgpolicyk8s.io` `PolicyReport` / `ClusterPolicyReport` CRDs that
**Kyverno already installs** (`crds.groups.wgpolicyk8s` is enabled by default in the Kyverno
chart). It installs no CRDs of its own, so `install.crds: Skip` is correct.

### Exposure via Cilium Gateway
The UI is published through the **shared** `taskflow-gateway` (Cilium, `cilium` gatewayClass)
exactly like Grafana:

```yaml
# gitops/platform/policy-reporter/route.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: policy-reporter-ui
  namespace: policy-reporter
spec:
  parentRefs:
    - name: taskflow-gateway
      namespace: taskflow
      sectionName: https          # :443 only; plaintext :80 is redirected by http-to-https-redirect
  hostnames:
    - "kyverno.${DOMAIN}"
  rules:
    - matches:
        - path: { type: PathPrefix, value: / }
      backendRefs:
        - name: policy-reporter-ui-oauth2-proxy
          port: 80
```

The Gateway's `allowedRoutes` selector (`gitops/apps/taskflow/gateway.yaml`) was extended to
include the `policy-reporter` namespace on **both** the `http` and `https` listeners — without
this the route is never programmed.

TLS is terminated by the Gateway using `taskflow-tls-secret`, which is issued from the
`letsencrypt-http01-production` ClusterIssuer.

### DNS & certificate
The UI is served with TLS using the **shared** `taskflow-jokelab-cert`
(`gitops/apps/taskflow/certificate.yaml`), which carries the `kyverno.jokelab.dev` SAN
alongside `jokelab.dev`, `www.jokelab.dev`, `grafana.jokelab.dev`, and `hubble.jokelab.dev`.

> **Ordering is critical.** A public DNS A/CNAME record for `kyverno.jokelab.dev` → WAN IP
> (Cloudflare-proxied via `cloudflare-ddns`, port-forwarded to Gateway IP `192.168.50.201`,
> with CoreDNS mapping internal lookups to `192.168.50.201`) **must exist before** the SAN is added.
> cert-manager solves the Let's Encrypt HTTP-01 challenge by reaching
> `http://kyverno.jokelab.dev/.well-known/acme-challenge/...` through the Gateway, which
> requires the hostname to resolve. If the SAN is added while the DNS record is missing, the
> cert stays `InProgress`, and because `taskflow-app` health-checks that Certificate
> (`wait: true`), the **main app Kustomization goes `Progressing`/`NotReady`** (`policy-reporter`
> keeps reconciling: its `taskflow-app` dependency only requires the app to have applied once).
> Create the DNS record first, then add the SAN; re-issuance validates and `taskflow-app`
> returns to Ready.
>
> **Hairpin NAT caveat.** Even when the DNS record exists and resolves to the Gateway's
> external IP, cert-manager's self-check may **time out** behind a router that doesn't
> support hairpin NAT (or has it disabled). The cert-manager pod resolves the domain to the
> **public** IP, sends the GET request, the packet leaves the LAN, and the router can't
> forward it back to the internal Gateway — so the challenge hangs `pending` with:
> ```
> Waiting for HTTP-01 challenge propagation: failed to perform self check GET request
> 'http://kyverno.jokelab.dev/.well-known/acme-challenge/...':
> context deadline exceeded (Client.Timeout exceeded while awaiting headers)
> ```
> **Fix a — CoreDNS override (permanent, in place):** Cluster-internal DNS resolves the
> public hostnames directly to the Gateway's internal IP. CoreDNS is managed by Flux, and the
> `hosts` block in `gitops/infrastructure/controllers/coredns/release.yaml` already maps the
> apex, `www.`, `grafana.`, `kyverno.` and `hubble.` to `${GATEWAY_IP}`. For a new hostname,
> add it to that line and let Flux apply it. Do not `kubectl patch` the `coredns` ConfigMap:
> the next Helm upgrade overwrites the patch, and until then it replaces the whole Corefile
> (the other hostnames and the cache settings).
>
> Once the name resolves to `192.168.50.201`, cert-manager's next retry of the challenge
> goes over the LAN and completes.
>
> **Fix b — DNS-01 challenge (alternative):** Switch the ClusterIssuer to use DNS-01 with a
> Cloudflare API token. This avoids HTTP-01 entirely and works through any NAT setup, but
> requires creating a SOPS-encrypted API token secret and modifying the ClusterIssuer.
>
> If the order is already `invalid`, cert-manager will not create a new CertificateRequest
> on its own — the controller sits on a retry backoff. To force a fresh attempt:
> ```bash
> # Nuclear option — delete the Certificate and let Flux recreate it
> kubectl -n taskflow delete certificate taskflow-jokelab-cert
> flux -n flux-system reconcile ks taskflow-app
> ```
> This resets all issuance state to zero; Flux re-applies the Certificate from Git and a new
> order is created immediately. See §10 Troubleshooting.

### Authentication (GitHub OAuth via oauth2-proxy)
The Policy Reporter UI's built-in GitHub OAuth has **no user/org allow-list**, so
`ui.oauth.enabled` is disabled and the UI is fronted by an oauth2-proxy
(`gitops/platform/policy-reporter/oauth2-proxy-release.yaml`):

- `provider = "github"` with `redirect_url = https://kyverno.jokelab.dev/oauth2/callback`
- Host-only `__Host-o2p-kyverno` cookie (`cookie_secure = true`, `cookie_samesite = "lax"`,
  no `cookie_domains`, `whitelist_domains = ["kyverno.jokelab.dev"]`) so the session cookie
  is never sent to `www.jokelab.dev` and never collides with `hubble.jokelab.dev`.
- Login is restricted with `github_users = ["stefanf81"]`; with no org/repo
  configured, every other GitHub account is rejected by oauth2-proxy.
- Pod-network isolation (`gitops/platform/policy-reporter/oauth2-proxy-network-policy.yaml`)
  default-denies cross-namespace ingress to `policy-reporter-ui:8080`, `policy-reporter:8080`
  (REST API), and the plugins, opening only `reserved:ingress` → `oauth2-proxy:4180` and
  `monitoring/vmagent` → `policy-reporter:8080` (`/metrics`), plus intra-namespace traffic and
  `host` (kubelet probes, `kubectl port-forward`).
- Credentials (`client-id` / `client-secret` / `cookie-secret`) live in the
  SOPS-encrypted `policy-reporter-ui-github-oauth` Secret
  (`policy-reporter-ui-oauth-secrets.yaml`). Create a GitHub OAuth App with the
  callback above, replace the `PLACEHOLDER_*` values, and re-encrypt:
  `sops -e -i gitops/platform/policy-reporter/policy-reporter-ui-oauth-secrets.yaml`.
  Until then login fails closed.
- The old `policy-reporter-github-oauth` secret (the UI's built-in OAuth) was removed on
  2026-12-13.
- The HTTPRoute targets the oauth2-proxy (`policy-reporter-ui-oauth2-proxy:80`),
  not the UI Service.

---

## 7. Verification

```bash
# Kustomizations
flux get kustomizations | grep -E 'infra-controllers|kyverno'

# Helm releases
flux get hr -n kyverno
flux get hr -n policy-reporter

# Pods
kubectl -n kyverno get pods            # admission + reports controller, 1/1
kubectl -n policy-reporter get pods    # policy-reporter, policy-reporter-ui, kyverno-plugin, trivy-plugin, trivy-operator-polr-adapter, policy-reporter-ui-oauth2-proxy

# CRDs (Kyverno-owned)
kubectl get crds | grep kyverno

# Policies + results
kubectl get validatingpolicies         # require-common-labels, disallow-latest-tag (READY true)
kubectl get imagevalidatingpolicies    # verify-taskflow-images, require-taskflow-image-scan (READY true)
kubectl get policyreports -A -o json | jq -r '.items[].results[]? | select(.source | startswith("Kyverno")) | "\(.policy) \(.result)"' | sort | uniq -c

# Route
kubectl -n policy-reporter get httproute policy-reporter-ui
```

Then open `https://kyverno.jokelab.dev` (after DNS + cert are ready).

---

## 8. Moving from Audit to Deny

1. Confirm the policy's background-scan results are all `pass` (§7); any `fail` is a resource
   that would be blocked on its next create or update.
2. Change `validationActions: [Audit]` → `[Deny]`, commit and push. Kyverno updates the policy's
   webhook (the `failurePolicy` stays whatever the policy sets).
3. Prove it with server-side dry runs, which persist nothing, for example:

   ```bash
   kubectl -n taskflow run kv-test --image=busybox --dry-run=server   # denied: untagged
   kubectl -n taskflow run kv-test --image=nginx:1.29.3 --dry-run=server   # allowed
   ```

4. Watch *Blocked admissions* on the Grafana Kyverno dashboard; Flux server-side dry runs that
   hit a Deny policy show up there and in the failing Kustomization's status.

For the image policies, prove it with the image the Deployment runs (allowed):

```bash
img=$(kubectl -n taskflow get deploy taskflow-backend -o jsonpath='{.spec.template.spec.containers[0].image}')
kubectl -n taskflow run kv-test --image="$img" --dry-run=server --command -- true   # allowed
```

Both image policies went to `Deny` without an Audit phase, once the deployed backend and
frontend digests (publish run 45242783629) had been checked on GHCR to carry the signature,
the provenance and the scan attestation.

**Back out:** set the policy back to `[Audit]` and push; nothing else needs undoing.

---

## 9. Rollback

- **Remove a policy:** delete its file + kustomization entry, commit. Flux prunes it.
- **Remove Policy Reporter:** delete `policy-reporter.yaml` from the cluster kustomization list
  and `gitops/platform/policy-reporter/`, commit. Flux prunes the release
  (and its owned resources). Optionally remove `kyverno.jokelab.dev` from the cert SAN and the
  `policy-reporter` entry from the Gateway `allowedRoutes`.
- **Remove Kyverno:** remove `kyverno` from `infrastructure/controllers/kustomization.yaml` and
  delete `gitops/apps/kyverno-policies/`, commit. Flux uninstalls the release (Kyverno-owned
  CRDs are removed with it).

---

## 10. Troubleshooting

| Symptom | Cause / Fix |
|---|---|
| `Helm install failed … invalid ownership metadata` on Kyverno | `install.crds: CreateReplace` set on the HelmRelease. Change to `Skip` (§4). |
| `policy-reporter-ui` HTTPRoute shows `Not Programmed` / no address | The `policy-reporter` namespace is missing from the Gateway `allowedRoutes` selector, or the Gateway (`taskflow-app`) hasn't reconciled yet. |
| Certificate `taskflow-jokelab-cert` stays `InProgress` after adding a new SAN | **Two common causes:** (1) DNS record for the new SAN doesn't exist yet — create it first (§6). (2) DNS exists but cert-manager self-check times out (hairpin NAT) — see next row. |
| HTTP-01 self-check times out with `context deadline exceeded` | Hairpin NAT: the router can't forward outbound traffic back to the internal Gateway. **Fix:** add the hostname to the CoreDNS `hosts` line in `gitops/infrastructure/controllers/coredns/release.yaml` so it resolves to the internal Gateway IP (`192.168.50.201`) — see §6 (Fix a). Alternative: switch to DNS-01 with Cloudflare API token. |
| cert-manager does **not** create a new CertificateRequest after a failed order | The Issuing controller sits on a retry backoff. Deleting the failed CR does **not** reset the timer. **Fix:** delete the Certificate and let Flux recreate it — `kubectl delete certificate -n taskflow taskflow-jokelab-cert && flux -n flux-system reconcile ks taskflow-app`. This resets all issuance state to zero. |
| No `KyvernoValidatingPolicy` results in `kubectl get policyreports -A` | Reports are generated asynchronously by the reports controller after its background scan (on policy change, then hourly). Wait ~1–2 min; if still empty, check `spec.evaluation.background.enabled` and `kubectl -n kyverno logs deploy/kyverno-reports-controller`. |
| A policy doesn't seem to evaluate a namespace | Check its `matchConstraints.namespaceSelector` and the global resource filters (§4); `kubectl get validatingpolicy <name> -o yaml` shows `WebhookConfigured` and `RBACPermissionsGranted` in `status`. |
| An image policy reports `fail` with `no matching attestations` or `signatures not found` | The digest was not published by `pushdockerimage.yml` from `main` (another branch, an older unsigned digest, or a run before the scan attestation existed). Check what is attached: `gh attestation verify oci://<image>@<digest> --repo stefanf81/taskflow-enterprise --cert-identity https://github.com/stefanf81/taskflow-enterprise/.github/workflows/pushdockerimage.yml@refs/heads/main`. |
| `verify-homelab-images` fails for the WAF image with `401`/`UNAUTHORIZED` or `no matching attestations` while `abuseipdb-sync` passes | `kyverno/ghcr-pull-secret` is missing or its token expired: the WAF package is private. Recreate it with the read-only token (`gitops/FLUX_BOOTSTRAP.md` §3); Kyverno picks it up without a restart. |
| An image policy reports an error fetching from `ghcr.io` or `tuf-repo-cdn.sigstore.dev` | Kyverno could not reach GHCR or the Sigstore TUF CDN; `kubectl -n kyverno logs deploy/kyverno-admission-controller`. With `failurePolicy: Ignore` the Pod is admitted and the background scan retries. |
| A Flux Kustomization fails with `admission webhook "vpol.validate.kyverno.svc-…" denied the request` | A manifest breaks a Deny policy; the message names the containers or labels. Fix the manifest, or add a `PolicyException` (§5) if the exception is intended. |

---

## 11. References
- Kyverno install (Helm): https://kyverno.io/docs/installation/installation/
- Kyverno chart (v3) values: https://github.com/kyverno/kyverno/tree/main/charts/kyverno
- Policy Reporter docs: https://kyverno.github.io/policy-reporter-docs/
- Policy Reporter chart: https://github.com/kyverno/policy-reporter
