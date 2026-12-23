# Open Work

The single, current list of what is still missing, verified against the code on 2026-11-21.
The dated reports in `reports/` explain *why* and *how* (options, YAML, verification,
rollback); their own status markers are frozen and partly out of date, so status lives here.
IDs are the `reports/REMEDIATION_PLAN_2026-10.md` IDs where one exists.

When an item lands, delete its row (or move a decision to the last table) in the same commit.

SEC-22 to SEC-29 and PERF-14 were added by the configuration review of 2026-12-07 (a static
read of the repository without cluster access; the evidence for each was re-checked in the
code that day). They have no entry in `reports/`.

Status: **Open**, **Partial** (the row says what remains), **Verify** (live-node state that
Git cannot show).

## Reliability

| ID | Item | Status | What remains | Where |
|---|---|---|---|---|
| REL-01 | Alerting: Alertmanager + receiver, dead-man's switch, alert rules (cert expiry, disk, Flux not-ready, Falco critical, node CPU saturation), Flux `Alert`, external probe | Partial | Alertmanager delivers `severity=critical` and `notify="true"` alerts to a webhook, and the logging pipeline has rules (`gitops/monitoring/logging/alert-rules.yaml`). Still: a real receiver URL in `alertmanager-secrets.yaml` (placeholder today), a dead-man's switch for `Watchdog`, tuning the bundled warning rules before routing them, the cert/disk/Flux/Falco rules, Flux `Provider`/`Alert`, an external probe | `gitops/monitoring/platform/release.yaml`, `gitops/monitoring/platform/alertmanager-secrets.yaml` |
| REL-02 | Off-host backups and recovery | Partial | Encrypted PostgreSQL backup command, database recovery targets and restore drill are in Git. Choose the off-host destination, activate the schedule and key escrow, and time a real recovery. Still open: point-in-time database recovery, VM and other PVC backups. Proxmox CSI attaches PV disks with `backup=0` | [Disaster recovery](DISASTER_RECOVERY.md), `scripts/postgres/backup.sh`, `scripts/postgres/restore.sh` |
| REL-05 | Certificates: DNS-01 wildcard or per-host certificates, `renewBefore`, expiry alert | Partial | ECDSA P-256 with `rotationPolicy: Always` is done; still one 5-SAN certificate over HTTP-01; no expiry alert. `renewBefore` stays at the default (renew at 2/3 of the lifetime, 30 days before a 90-day certificate expires, as Let's Encrypt recommends). `--enable-gateway-api` is not deprecated (cert-manager v1.21.3) and the `gatewayHTTPRoute` solver needs it | `gitops/apps/taskflow/certificate.yaml` |
| MAIL-01 | SMTP for the backend | Open | Mail is simulated, so customers get no verification code (they cannot open their bookings, taskflow-enterprise ADR-025) and no reminders. Set `APP_NOTIFICATION_GATEWAY=smtp` and the `APP_NOTIFICATION_SMTP_*` settings (password in a SOPS secret), then remove `APP_REQUIRE_NOTIFICATION_DELIVERY: "false"` | `gitops/apps/taskflow/configmap.yaml` |
| REL-08 | Automated k3s upgrades (system-upgrade-controller) and OS reboots (kured) | Open | Only after REL-01 and REL-02 | — |
| HA-01 | 3-node HA (embedded etcd or Talos, API VIP, storage decision) | Open (long-term) | CIL-01/CIL-02 and WireGuard become relevant with a second node | — |
| OBS-01 | Tracing backend: OTel Collector → Tempo instead of in-memory Jaeger | Open (long-term) | Jaeger all-in-one keeps 5000 traces in memory | `gitops/apps/taskflow/jaeger.yaml` |
| OBS-02 | k3s `/metrics` body outgrows vmagent's scrape limit | Done | Both scrapes failed from 2026-11-19 to 2026-11-24. `max_scrape_size: 48MiB` protects both targets. On 2026-12-18 all nine `disabled-metrics` exclusions were verified on the running node after restart; both targets recovered to `up=1`. The Terraform snippet sets the exclusions on new nodes | `gitops/monitoring/platform/release.yaml`, `modules/proxmox/templates/cloud-init.yaml.tftpl`, `NODE_HOST_TUNING.md` §3.7 |

## Security

| ID | Item | Status | What remains | Where |
|---|---|---|---|---|
| SEC-01 | Origin reachable without Cloudflare (router port-forward) | Open | Cloudflare Tunnel + WAF `trusted_proxies` change + Gateway ingress policy; then close router 80/443 and retire DDNS | `gitops/apps/taskflow/cloudflare-ddns.yaml`, `gitops/infrastructure/configs/cilium/abuseipdb-ingress-deny.yaml` |
| SEC-02 | k3s secrets encryption at rest | Open | No `secrets-encryption` in the k3s config; the plan has the live-node procedure (two restarts) | `modules/proxmox/templates/cloud-init.yaml.tftpl` |
| SEC-03 | Database least privilege (app owner role, `pg_monitor` exporter role) | Partial | Done in Git and rehearsed (`docs/SEC03_DB_ROLES.md`): `taskflow_app` pool, Flyway as `taskflow_migrator`, exporter on `pg_monitor`. Still: a migrate-only Job so the migrator credentials leave the backend pod (needs the backend image) | `scripts/postgres/`, `gitops/apps/taskflow/backend.yaml`, `postgres-exporter.yaml` |
| SEC-04 | Egress control, staged in Cilium audit mode (SEC-04a) | Partial | Restricted: both WAFs, both metric exporters, `abuseipdb-sync`, Renovate; Postgres, Redis and Jaeger have no egress at all. Still allow-all: backend (SMTP relay not enumerated), frontend, cloudflare-ddns, the other namespaces; no cluster-wide baseline | `gitops/apps/taskflow/namespace-default-deny.yaml`, `gitops/apps/taskflow/default-deny.yaml` |
| SEC-06 | Image automation pushes unreviewed commits to `main` with the sync credential | Partial | PR validation exists. Still: push to `main`, one PAT for sync and push, no HelmRelease rendering in CI | `gitops/clusters/taskflow/image-automation/update-automation.yaml` |
| SEC-08 | Security headers, Grafana session hardening | Partial | The shop (frontend nginx) and the API (Spring Security) send HSTS/nosniff/Referrer-Policy and more; the Grafana, Hubble and Kyverno routes set HSTS, nosniff and Referrer-Policy with a Gateway `ResponseHeaderModifier`. Still: no HSTS on the apex redirect (Cloudflare edge HSTS is the simplest place), no CSP on Grafana, Grafana login lifetimes unset | `gitops/apps/taskflow/http-redirect.yaml`, `gitops/monitoring/platform/release.yaml` |
| SEC-09 | Falco least privilege; detections to Alertmanager | Partial | Falco runs with four capabilities instead of `privileged`, `system-cluster-critical`, rules from the image (no falcoctl). Open: detections reach no one (Falcosidekick writes PolicyReports only; needs REL-01 alerting) | `gitops/infrastructure/controllers/falco/release.yaml` |
| SEC-10 | Scanning the privileged platform images | Open | In-cluster scanning was rejected (see below), except for `trivy-system`, Trivy's own one-container workloads (2026-12-13, `docs/TRIVY_SECURITY_SCANNING.md` §3); a scheduled CI `trivy image`/`trivy k8s` run for the other platform images is still missing | `.github/workflows/` |
| SEC-12 | Supply chain: cosign signing, Kyverno `ImageValidatingPolicy` + registry allow-list, digest pins everywhere | Partial | SBOM, provenance, hadolint and the Trivy gate are done for both image builds. The TaskFlow backend/frontend images are signed and attested by taskflow-enterprise's publish workflow and checked by `verify-taskflow-images` and `require-taskflow-image-scan` (Deny, fail-open). The WAF and `abuseipdb-sync` images are signed and attested by `.github/workflows/publish-image.yaml` and checked by `verify-homelab-images` (Deny; both pin signed revisions, WAF `r17` and `abuseipdb-sync` `0.3.5-r12`). Open: allow-list; chart-level images that are tag-only | `.github/workflows/build-*.yaml`, `gitops/apps/kyverno-policies/` |
| SEC-14b | Stale `policy-reporter-github-oauth` Secret | Partial | Secret removed from Git and the cluster, and the UI proxy has real credentials (2026-12-13). Still to do in GitHub: revoke or delete the old OAuth app (client ID `Ov23litZ4P4RUSufJobe`) | GitHub → Settings → Developer settings → OAuth Apps |
| SEC-15 | Kubernetes API audit log | Done | The policy and flags are in the snippet for new nodes. Enabled on the running node on 2026-12-18 and verified with a server-side dry-run event in `audit.log`. Shipping the log to Loki remains under PERF-10 | `modules/proxmox/templates/cloud-init.yaml.tftpl`, `NODE_HOST_TUNING.md` §3.7 |
| SEC-16 | Provisioning hygiene | Partial | Installer pinning done. Open: `root@pam` token and root SSH for the provider; node SSH host key not pinned | `providers.tf`, `modules/k3s-kubeconfig/main.tf` |
| SEC-17 | Backend RSA private key in an env var; heap dumps | Open | Mount the key as a file; decide on heap dumps | `gitops/apps/taskflow/backend.yaml` |
| SEC-18 | Tetragon next to Falco; Cilium mutual auth | Open (long-term) | — | — |
| SEC-19 | Secrets outside Git (ESO + a vault), SOPS for bootstrap only | Open (long-term) | — | — |
| SEC-20 | Leftover hardening | Open (low) | Alloy runs as root with a hostPath | `gitops/monitoring/logging/alloy-release.yaml` |
| SEC-21 | WAF false positives on free text (blocking PL2, empty exclusion files) | Open | Six legitimate requests are blocked today and pinned as known false positives in `tests/benign-corpus.py` (review comments, catalog name/description, time-off reason, a service name with `&` and parentheses). Check Loki for those rule IDs on `application="taskflow-backend"`, then request-scoped exclusions per field, or PL1 blocking with `detection_paranoia_level=2` while tuning; flip each case to `PASS` with its exclusion | `gitops/apps/taskflow/backend-waf.yaml`, `images/taskflow-caddy-coraza/tests/benign-corpus.py` |
| SEC-22 | Client IP may be spoofable through a Cloudflare Worker | Verify | Both WAFs skip every Cloudflare range when walking `X-Forwarded-For`, and a Worker in any Cloudflare account sends from those ranges. If Cloudflare passes a Worker-set `X-Forwarded-For` through, the per-IP rate limits (including the auth limit) can be bypassed. Test with one request from a Worker in another account. If it works: a Cloudflare WAF rule on `cf.worker.upstream_zone`, or `CF-Connecting-IP` once the tunnel (SEC-01) is the only path | `gitops/apps/taskflow/backend-waf.yaml`, `frontend-waf.yaml` (`trusted_proxies`) |
| SEC-23 | Admin UIs on the public Gateway without WAF or rate limit | Open | Grafana, Hubble UI and Policy Reporter are routed straight from the internet-facing Gateway (the last two behind oauth2-proxy, none behind the Coraza WAF). Decide: LAN/VPN-only Gateway or Cloudflare Access. `hubble.${DOMAIN}` is a DNS-only (grey-cloud) record that resolves to the home IP (1.1.1.1 and 8.8.8.8, 2026-12-18), so it bypasses Cloudflare; cloudflare-ddns sets `proxied` only on creation, so switch it in the Cloudflare dashboard | `gitops/monitoring/platform/routes.yaml`, `gitops/monitoring/platform/release.yaml`, `gitops/platform/hubble-ui/route.yaml`, `gitops/platform/policy-reporter/route.yaml` |
| SEC-24 | No host firewall on the node | Open | API server 6443, kubelet 10250, SSH and the unauthenticated node-exporter and Cilium/Envoy metrics ports are open to the whole LAN. Cilium `hostFirewall` with a node-scoped policy (stage in audit mode), or nftables rules in the cloud-init snippet plus the same step on the running node | `gitops/infrastructure/controllers/cilium/release.yaml`, `modules/proxmox/templates/cloud-init.yaml.tftpl` |
| SEC-27 | Network policies wider than the vmagent-only pattern | Open (low) | (1) every `monitoring` pod reaches every other. The VMSingle admin endpoints now need an authKey and the Loki delete API is disabled, so what remains is the per-service policy matrix (a 15-minute Hubble capture of 2026-12-18 is the starting point; stage it in audit mode); (2) Loki :3100 is open to the whole `abuseipdb` namespace, not the sync pod; (3) the `abuseipdb` scrape rule admits the whole `monitoring` namespace, not vmagent; (4) the ACME solver's :8089 accepts any source; (5) Falco egress is still open and its comment still gives falcoctl downloads as the reason, although falcoctl is off | `gitops/monitoring/platform/network-policies.yaml`, `gitops/platform/abuseipdb/network-policy.yaml`, `gitops/apps/taskflow/namespace-default-deny.yaml`, `gitops/infrastructure/controllers/falco/network-policy.yaml` |
| SEC-29 | k3s token in plaintext in the cloud-init snippet | Open (low) | The snippet with `token:` stays on the Proxmox `local` datastore after bootstrap (the same token is in local state, IAC-01). Restrict or remove the snippet after first boot, or rotate the token once the node is up | `modules/proxmox/templates/cloud-init.yaml.tftpl` |

## Performance and networking

| ID | Item | Status | What remains | Where |
|---|---|---|---|---|
| PERF-07 | JVM flags | Partial | `-XX:+UseCompactObjectHeaders` (needs the backend image's AOT cache retrained) | `gitops/apps/taskflow/backend.yaml` |
| PERF-10 | Logging pipeline | Partial | Ship the host's K3s audit log to Loki (requires a file reader on the node). Optional: Alloy DaemonSet reading files instead of API log streaming; VictoriaLogs | `gitops/monitoring/logging/alloy-release.yaml` |
| CIL-01 | Cilium native routing (`routingMode: native`, `autoDirectNodeRoutes`) | Open | Planned window; re-check the `cilium_host` address the WAFs trust afterwards. Procedure: `reports/CILIUM_REVIEW_2026-10.md` §4.2 | `gitops/infrastructure/controllers/cilium/release.yaml` |
| CIL-03 | `gatewayAPI.enableAlpn` (HTTP/2 from Cloudflare to Envoy) | Open | Does not need SEC-01 (`reports/NETWORK_REVIEW_2026-10.md` §2.6) | same |
| CIL-04 | Cilium operator dashboard | Open (low) | Agent and Hubble dashboards are vendored; the operator one is not | `gitops/monitoring/app/dashboards/` |
| LB-01 | Dedicated pool (or `serviceSelector`) for the Gateway IP `192.168.50.201` | Open | It sits inside the shared `.200–.250` pool | `gitops/infrastructure/configs/cilium/ippool.yaml` |
| NET-01 | Cloudflare Smart Tiered Cache | Open | Dashboard setting, not in Git | — |

## Platform and IaC

| ID | Item | Status | What remains | Where |
|---|---|---|---|---|
| FLUX-01 | HelmRelease `driftDetection` | Open (optional) | None of the 18 HelmReleases sets it | — |
| FLUX-02 | Shared HelmRelease defaults (remediation, `crds`) via a Kustomize patch | Open (low) | Every HelmRelease repeats the block | — |
| FLUX-03 | Flux `Receiver` (GitHub webhook) | Open (optional) | — | — |
| IAC-01 | IaC hardening | Partial | CI fmt/validate/tflint/kubeconform done; `null_resource` → `terraform_data` and `tofu test` (mocked provider) done 2026-12-21; open: encrypted remote state, IaC config scan, `tofu plan` in CI | `modules/k3s-kubeconfig/main.tf`, `versions.tf`, `tests/` |
| OS-01 | Talos Linux | Open (long-term) | — | — |
| NET-03 | Dual-stack IPv6 | Open (long-term) | ISP-dependent | — |
| LIVE-01 | One-off steps on the running node | Verify | kube-proxy disabled and `KUBE-*` chains flushed (PERF-01); all k3s flags in `config.yaml`, unit runs `k3s server` (REL-00); `/etc/cloud/cloud-init.disabled`; `local-storage` and the packaged CoreDNS disabled; `tcp_mtu_probing`; NIC multiqueue active | `docs/NODE_HOST_TUNING.md` §3 |

## Suggested order

From the 2026-12-07 review; the IDs are the rows above.

1. REL-02 (backups), REL-01 (alerting), SEC-01 (origin without Cloudflare), SEC-02 (secrets
   encryption), SEC-06 (unreviewed pushes to `main`): each outweighs every item added that day.
2. SEC-27: manifest-only changes that CI can validate.
3. SEC-22: one test request decides whether there is anything to fix.
4. SEC-23: needs a decision on how the admin UIs should be reachable.
5. SEC-24 and SEC-29: OpenTofu and live-node changes, with a `tofu plan` and a node step.

## Decided against (keep the reason)

| Item | Decision | Reason / where |
|---|---|---|
| Trivy Operator on platform namespaces (SEC-10) | Rejected in-cluster | Scan jobs for excluded pods still ran (upstream trivy-operator #2817) and exceeded node headroom; allowlist `taskflow,abuseipdb`, plus `trivy-system` for the scanner's own images (`docs/TRIVY_SECURITY_SCANNING.md` §3) |
| Policy Reporter REST off (SEC-05/14c) | Rejected | The chart enables REST whenever the UI is on; namespace default-deny covers it |
| CoreDNS `autopath @kubernetes` | Rejected | Breaks `toFQDNs` for `abuseipdb-sync` (`gitops/infrastructure/controllers/coredns/release.yaml`) |
| oauth2-proxy scope `user:email` only | Rejected | The GitHub provider needs `read:org` |
| kubelet static CPU manager (PERF-02 option B) | Rejected | Pins only Guaranteed pods with whole CPUs (`docs/NODE_HOST_TUNING.md` §2) |
| Postgres `hostUsers: false` | Deferred | Needs an idmapped mount of the CSI volume |
| `bpf.datapathMode: netkit` (CIL-02) | Deferred | Node rebuild only, after a released fix for cilium#47913 |
| HTTP HelmRepository for the VM stack, Loki, Alloy, metrics-server, trivy-operator | Kept | No (or stale) OCI chart; the CI validators read the HTTP index |
| Exporters as native sidecars; one shared WAF base | Rejected | Separate lifecycles and simpler diffs |
| Cilium `endpointRoutes`, `socketLB.hostNamespaceOnly`, BIG TCP, DSR/maglev, `envoy.enabled: false` | Do not copy | Would change the Envoy → WAF source address the WAFs trust (`reports/CILIUM_REVIEW_2026-10.md` §3) |
| h2c WAF → backend, Caddy `lb_try_duration`/`encode`, NodeLocal DNSCache, HTTPRoute retries | Rejected | `reports/NETWORK_REVIEW_2026-10.md` §2.7 |
| `spec.ignore` on the Flux GitRepository so docs/CI commits skip reconciliation | Rejected | The artifact revision is the commit hash, so every commit to `main` still requeues all Kustomizations; `ignore` only shrinks the archive. Content-based revisions need `ArtifactGenerator` (source-watcher) and re-pointing every Kustomization's source, too much for the few commits that touch nothing under `gitops/` |

## Closed

Done and verified in code on 2026-11-21: REL-00, REL-03, REL-04, REL-06, REL-07, SEC-05,
SEC-07, SEC-11, SEC-14a, PERF-01 to PERF-06, PERF-08, PERF-09, PERF-11, PERF-12, and the
NETWORK_REVIEW §2.1–2.3/2.5 and CILIUM_REVIEW §4.1/4.3 items. See `git log` for the changes.

Done on 2026-12-14: PERF-14 (Loki limit 640Mi after a measured 463Mi peak against 512Mi).

Done on 2026-12-18: PERF-13 (`GOMEMLIMIT=115MiB` on `abuseipdb-sync`), SEC-26 (L2
`externalIPs: false`), the `/tmp` part of PERF-07 (256Mi `sizeLimit`, ephemeral-storage
request/limit on the backend), the Grafana part of SEC-23 (`auth.basic.enabled: false`;
the sidecars no longer call the reload API, Reloader restarts Grafana on datasource changes).
Also on 2026-12-18: SEC-13 (metrics-server verifies the kubelet certificate against
`k3s-server-ca`), SEC-28 (backend WAF answers 404 outside `/api/*`), most of SEC-20
(Jaeger read-only root, `CLOUDFLARE_API_TOKEN`, `flux-system` enforces `restricted`), the
`pg_hba` part of SEC-03 (`postgres` rejected over the network, loopback no longer trusted;
`docs/SEC03_DB_ROLES.md`).
