# Hubble UI + CLI Setup

Public Hubble network observability at `https://hubble.jokelab.dev` with GitHub OAuth authentication, plus local `cilium`/`hubble` CLI for flow inspection.

## Architecture

```
Browser → Cloudflare → Cilium Gateway (TLS) → oauth2-proxy (GitHub OAuth) → Hubble UI (kube-system)
                                                                                   ↑
Local CLI → kubectl port-forward → Hubble Relay (kube-system) ──────────────────────┘
```

### Components

| Component | Namespace | Service | Port | Purpose |
|-----------|-----------|---------|------|---------|
| Hubble UI | `kube-system` | `hubble-ui` | 80 | Web interface for network flow visualization |
| Hubble Relay | `kube-system` | `hubble-relay` | 80 → 4245 | gRPC relay for Hubble UI and CLI access |
| oauth2-proxy | `hubble-ui` | `hubble-ui-oauth2-proxy` | 80 → 4180 | GitHub OAuth authentication proxy |
| Cilium Agent | `kube-system` | — | — | eBPF dataplane + Hubble exporter |

### Traffic Flow (Public)

1. Browser requests `https://hubble.jokelab.dev`
2. Cloudflare proxies to the WAN address, which port-forwards to the Gateway
   LoadBalancer IP `192.168.50.201` (`GATEWAY_IP`)
3. Cilium Gateway terminates TLS (certificate: `taskflow-tls-secret`)
4. HTTPRoute `hubble-ui` routes `/` → `hubble-ui-oauth2-proxy:80` (the
   Service forwards to oauth2-proxy's container port 4180)
5. oauth2-proxy checks GitHub session cookie
6. If no session: redirects to GitHub OAuth → callback at `https://hubble.jokelab.dev/oauth2/callback`
7. If authenticated: forwards request to `hubble-ui.kube-system.svc.cluster.local:80`
8. Hubble UI displays live network flows from eBPF

### Traffic Flow (CLI)

```bash
kubectl port-forward -n kube-system svc/hubble-relay 4244:80
# hubble observe → 127.0.0.1:4244 → hubble-relay:80 → Cilium Agent
```

## Resources

### Hubble UI (`gitops/platform/hubble-ui/`)

| File | Resource |
|------|----------|
| `namespace.yaml` | `hubble-ui` namespace |
| `repository.yaml` | OCIRepository `oauth2-proxy` (`oci://ghcr.io/oauth2-proxy/charts/oauth2-proxy`, tag 10.7.4) |
| `release.yaml` | HelmRelease `hubble-ui-oauth2-proxy` (oauth2-proxy chart 10.7.4, host-only `__Host-o2p-hubble` cookie) |
| `route.yaml` | HTTPRoute `hubble-ui` → `hubble-ui-oauth2-proxy:80` (container port 4180) |
| `hubble-ui-secrets.yaml` | SOPS-encrypted Secret (GitHub OAuth credentials) |
| `network-policy.yaml` | CiliumNetworkPolicies `hubble-ui-ingress-default-deny` + `allow-gateway-to-hubble-ui` (paired with `gitops/infrastructure/configs/cilium/hubble-isolation.yaml` in `kube-system`) |
| `kustomization.yaml` | Kustomization listing all resources |

### Wiring elsewhere (change these together when renaming the host)

| File | What it holds for Hubble |
|------|--------|
| `gitops/infrastructure/controllers/cilium/release.yaml` | `hubble`, `hubble.relay`, `hubble.ui`, `hubble.metrics`, flow export |
| `gitops/infrastructure/controllers/coredns/release.yaml` | `hubble.jokelab.dev` in the hairpin-NAT `hosts` block |
| `gitops/apps/taskflow/certificate.yaml` | `hubble.jokelab.dev` SAN |
| `gitops/apps/taskflow/gateway.yaml` | `hubble-ui` namespace in both listeners' `allowedRoutes` |
| `gitops/apps/taskflow/http-redirect.yaml` | `hubble.jokelab.dev` in the HTTP→HTTPS redirect |
| `gitops/apps/taskflow/cloudflare-ddns.yaml` | `hubble.jokelab.dev` DNS record |
| `gitops/clusters/taskflow/hubble-ui.yaml` | Flux Kustomization (listed in `kustomization.yaml` there) |

## GitHub OAuth App

- **Application name**: `Hubble UI`
- **Homepage URL**: `https://hubble.jokelab.dev`
- **Callback URL**: `https://hubble.jokelab.dev/oauth2/callback`
- **Client ID and client secret**: stored in the SOPS-encrypted `hubble-ui-github-oauth` Secret
- **Access restriction**: `github_users = ["stefanf81"]` in the oauth2-proxy `configFile` — every other GitHub account is rejected

### Authentication & Session Isolation

Kyverno Policy Reporter (`kyverno.jokelab.dev`) and Hubble UI (`hubble.jokelab.dev`) are
both fronted by dedicated `oauth2-proxy` deployments (`/oauth2/callback` on each host), each
with its own GitHub OAuth App, SOPS-encrypted Secret, and host-only `__Host-` cookie
(`__Host-o2p-hubble` and `__Host-o2p-kyverno`, `cookie_samesite = "lax"`, no `cookie_domains`,
and single-host `whitelist_domains`). Omitting `cookie_domains` ensures neither admin session
cookie is sent to `www.jokelab.dev` or `grafana.jokelab.dev` and signing into one UI never
overwrites the other's session.

The oauth2-proxy Helm chart reads credentials from `config.existingSecret`. The
Secret must use its required keys: `client-id`, `client-secret`, and `cookie-secret`.
The Flux `hubble-ui` Kustomization decrypts this Secret with the `sops-age` key
before applying it. Supplying values through the chart's `env` field is ineffective:
the chart-generated credential environment variables take precedence.

## Local CLI Setup

### Installation

```bash
# cilium CLI (latest release)
curl -s -L https://github.com/cilium/cilium-cli/releases/latest/download/cilium-darwin-amd64.tar.gz | tar xz -C ~/bin cilium

# hubble CLI (latest release; keep it compatible with the cluster)
curl -s -L https://github.com/cilium/hubble/releases/latest/download/hubble-darwin-amd64.tar.gz | tar xz -C ~/bin hubble
chmod +x ~/bin/cilium ~/bin/hubble
```

### Usage

```bash
# Start port-forward (run in background)
nohup kubectl port-forward -n kube-system svc/hubble-relay 4244:80 &

# Check connectivity
~/bin/hubble status --server 127.0.0.1:4244

# Observe all flows
~/bin/hubble observe --server 127.0.0.1:4244

# Filter by namespace
~/bin/hubble observe --server 127.0.0.1:4244 -n taskflow

# Filter by verdict (dropped traffic)
~/bin/hubble observe --server 127.0.0.1:4244 --verdict DROPPED

# Filter by pod
~/bin/hubble observe --server 127.0.0.1:4244 -l app=taskflow-frontend-waf

# Filter by DNS
~/bin/hubble observe --server 127.0.0.1:4244 --dns

# Cilium status
~/bin/cilium status

# Cilium connectivity test
~/bin/cilium connectivity test
```

## Cilium Hubble Configuration

Set in `gitops/infrastructure/controllers/cilium/release.yaml` (excerpt; the
release also sets `rollOutPods` and per-container resources for Relay and UI):

```yaml
hubble:
  enabled: true
  relay:
    enabled: true
  ui:
    enabled: true
  metrics:
    enabled:
      - dns
      - drop
      - tcp
      - flow
      - icmp
      - httpV2
```

### mTLS certificates

The agent's Hubble server and Relay talk mTLS with certificates issued from the
`cilium-ca` Secret (`kube-system`). `hubble.tls.auto.method: cronJob` renews them: a
`hubble-generate-certs-<hash>` Job whenever a chart install/upgrade changes the job
spec, and the `hubble-generate-certs` CronJob at 03:17 on the 1st of every fourth
month. Each run replaces `hubble-server-certs` and `hubble-relay-client-certs` with
365-day certificates (Relay's own listener has no TLS here, so there are no Relay
server or UI client certificates).

The CA itself is **not** renewed. certgen v0.4.14 creates `cilium-ca` once with its
default 3-year validity and reuses it afterwards, and the chart runs it with
`--ca-enforce-validity-throughout-leaves-duration=true`: once the CA has less than
365 days left (about two years after it was created), every run fails instead of
issuing certificates that outlive the CA. Then rotate the CA: delete `cilium-ca`
and start a run (below); it creates a new CA and new leaves, then restart Relay.

```bash
# Expiry of the server certificate and of the CA
kubectl -n kube-system get secret hubble-server-certs -o jsonpath='{.data.tls\.crt}' \
  | base64 -d | openssl x509 -noout -enddate
kubectl -n kube-system get secret cilium-ca -o jsonpath='{.data.ca\.crt}' \
  | base64 -d | openssl x509 -noout -enddate
# Renew now
kubectl -n kube-system create job --from=cronjob/hubble-generate-certs hubble-certs-$(date +%s)
```

### Hubble metrics in Grafana (`Hubble Flows`)

The Hubble metrics above are scraped by VictoriaMetrics (`hubble-metrics`
VMServiceScrape) and shown in the **Hubble Flows** dashboard (Platform folder):
flows processed, drops by reason, DNS queries and response types, TCP flags,
ICMP and HTTP. It is vendored from the Cilium chart; panels for metrics this
cluster does not produce were removed (`gitops/monitoring/app/dashboards/SOURCE.md`).
The **Cilium Agent** dashboard next to it covers the datapath itself: BPF map
pressure, drops, policy regeneration and endpoint health.

### Flow export to Loki (`Blocked Sources`)

Hubble telemetry is also used as a data source for Grafana without the Hubble
UI. The static exporter writes dropped/error flows to a rotated file on the
node, and Alloy ships that file to Loki:

```yaml
# gitops/infrastructure/controllers/cilium/release.yaml
hubble:
  export:
    static:
      enabled: true
      filePath: /var/run/cilium/hubble/events.log
      allowList:
        - '{"verdict":["DROPPED","ERROR"]}'
      fieldMask: [time, verdict, drop_reason_desc, is_reply, traffic_direction,
                  IP, l4, source.identity, source.namespace, source.pod_name,
                  destination.identity, destination.namespace, destination.pod_name,
                  node_name]
```

Alloy mounts `/var/run/cilium/hubble` read-only and tails `events.log`
(`{job="hubble-flows"}`). Grafana dashboard **Blocked Sources** parses source
IPs, ports and drop reasons at query time. Envoy-enforced L7 denials at
`reserved:ingress` (e.g. the AbuseIPDB CIDR deny) carry no `drop_reason_desc`
and are shown as `No reason recorded (Envoy denials, incl. AbuseIPDB)`. See
`docs/ABUSEIPDB_CILIUM_BLOCKLIST.md` for the full pipeline.

## Network Policy

Pod-network isolation covers both namespaces so no compromised in-cluster pod can bypass `oauth2-proxy`:
- **In `hubble-ui` (`gitops/platform/hubble-ui/network-policy.yaml`):** `hubble-ui-ingress-default-deny` denies all pod ingress in the namespace except from `host` (probes, port-forward), and `allow-gateway-to-hubble-ui` allows only the Cilium Gateway (`reserved:ingress`) to reach `oauth2-proxy` on TCP `4180`.
- **In `kube-system` (`gitops/infrastructure/configs/cilium/hubble-isolation.yaml`):** `restrict-hubble-ui-ingress` restricts `hubble-ui` (`k8s-app: hubble-ui`, container port `8081`) to `hubble-ui/oauth2-proxy` + `host`, and `restrict-hubble-relay-ingress` restricts `hubble-relay` (`k8s-app: hubble-relay`, gRPC port `4245`) to `kube-system/hubble-ui` + `host` (`cilium hubble port-forward` / `kubectl port-forward`).

## Reconcile Commands

```bash
# Reconcile Cilium (enables Hubble)
flux reconcile helmrelease cilium -n kube-system --force

# Reconcile and decrypt the hubble-ui stack
flux reconcile kustomization hubble-ui -n flux-system --with-source

# Force reconcile oauth2-proxy
flux reconcile helmrelease hubble-ui-oauth2-proxy -n hubble-ui --force

# Check all resources
kubectl get pods -n hubble-ui
kubectl get pods -n kube-system -l k8s-app=hubble-ui
kubectl get svc -n kube-system | grep hubble
kubectl get httproute hubble-ui -n hubble-ui
```

## Troubleshooting

### oauth2-proxy CrashLoopBackOff

**Cause**: Missing `email_domains` or `authenticated-emails-file` in oauth2-proxy config.

**Fix**: Ensure the `configFile` includes `email_domains = ["*"]` plus the allow-list:
```yaml
configFile: |-
  provider = "github"
  email_domains = ["*"]
  github_users = ["stefanf81"]
  ...
```

### GitHub returns 404 from `/login/oauth/authorize`

**Cause**: oauth2-proxy is sending an unrecognized client ID. The common cause is
letting the Helm chart generate its own placeholder Secret instead of configuring
`config.existingSecret`.

**Fix**:
1. Confirm the GitHub OAuth App callback is exactly `https://hubble.jokelab.dev/oauth2/callback`.
2. Confirm the deployment reads `hubble-ui-github-oauth:client-id`:
   ```bash
   kubectl get deploy hubble-ui-oauth2-proxy -n hubble-ui \
     -o jsonpath='{range .spec.template.spec.containers[0].env[*]}{.name}{"="}{.valueFrom.secretKeyRef.name}{":"}{.valueFrom.secretKeyRef.key}{"\n"}{end}'
   ```
3. Confirm startup logs show the registered Client ID:
   ```bash
   kubectl logs -n hubble-ui deploy/hubble-ui-oauth2-proxy --tail=20
   ```

### Cookie secret is rejected

**Cause**: oauth2-proxy requires a literal 16, 24, or 32-byte cookie secret.

**Fix**: Generate and SOPS-encrypt a 32-character value, then restart the proxy:
```bash
openssl rand -hex 16
kubectl delete pod -n hubble-ui -l app.kubernetes.io/name=oauth2-proxy
```

### Hubble UI shows "No flows"

**Cause**: Hubble or Hubble Relay not running, or eBPF not loaded (the UI reads flows through Relay, not from the Hubble metrics).

**Fix**:
```bash
~/bin/cilium status  # Check eBPF dataplane
kubectl logs -n kube-system -l k8s-app=cilium --tail=20  # Check Cilium logs
```

If Relay logs `x509: certificate has expired` (or `Failed to create peer client`),
the mTLS certificates ran out: renew them as shown under
[mTLS certificates](#mtls-certificates), then
`kubectl -n kube-system rollout restart deploy/hubble-relay`.

### Hubble CLI connection refused

**Cause**: Port-forward not running.

**Fix**:
```bash
pkill -f "kubectl port-forward.*hubble-relay"
nohup kubectl port-forward -n kube-system svc/hubble-relay 4244:80 &
~/bin/hubble status --server 127.0.0.1:4244
```

### Hubble CLI version mismatch warning

**Cause**: The CLI is older than the Hubble Relay shipped with the
[pinned Cilium chart](../gitops/infrastructure/controllers/cilium/repository.yaml).

**Fix**: Update CLI:
```bash
curl -s -L https://github.com/cilium/hubble/releases/latest/download/hubble-darwin-amd64.tar.gz | tar xz -C ~/bin hubble
```

### GitHub OAuth redirect loop

**Cause**: Cookie domain mismatch or callback URL incorrect.

**Fix**: Verify:
- GitHub OAuth App callback URL is exactly `https://hubble.jokelab.dev/oauth2/callback`
- oauth2-proxy has no `cookie_domains` (host-only `__Host-o2p-hubble` cookie) and `whitelist_domains = ["hubble.jokelab.dev"]`
- Browser is accessing `https://hubble.jokelab.dev` (not `http`)

### DNS not resolving hubble.jokelab.dev

**Cause**: `/etc/hosts` entry missing.

**Fix**:
```bash
sudo sh -c 'echo "192.168.50.201 hubble.jokelab.dev" >> /etc/hosts'
```

## Security Notes

- Cookie is secure-only (HTTPS)
- Cookie is host-only (`__Host-o2p-hubble`, no `Domain`), sent only to `hubble.jokelab.dev`
- oauth2-proxy runs with read-only root filesystem (chart default)
- CiliumNetworkPolicy limits ingress to Gateway only (plus `host`)
- Hubble UI has no public LoadBalancer or NodePort
