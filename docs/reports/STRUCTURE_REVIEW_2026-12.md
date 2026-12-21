# Repository Structure Review — December 2026

Snapshot of 2026-12-21 (branch `claude/elegant-albattani-15t1ea`, based on `b520879`).
It asks whether the folder layout and the OpenTofu and Flux code match current practice,
and records what was changed and what is only recommended. Status lives in
[`BACKLOG.md`](../BACKLOG.md); this file is frozen at its date.

## 1. Verdict

The GitOps tree **already follows the layout the Flux project recommends** for a monorepo
(`clusters/<name>` entrypoint, `infrastructure/{controllers,configs}` split, `apps/`,
`dependsOn` ordering, Flux managed by the Flux Operator through a `FluxInstance`).
13 of the 18 Helm charts already come from `OCIRepository` + `chartRef`. CI pins actions by
SHA and runs zizmor and actionlint. A big-bang restructure (for example renaming `gitops/`
to `kubernetes/` to look like the home-ops repos) would cost far more than it returns:
**~600 path references in 103 files**, including Renovate `managerFilePatterns`, CI path
filters, validators, runbooks and the live Flux sync path.

The gaps are smaller and specific:

1. The OpenTofu code used older conventions: a 280-line cloud-init heredoc inside `main.tf`,
   `null_resource`, outputs mixed into `main.tf`, `providers.tf` holding version pins,
   no root outputs and no tests. **Fixed in this change (§3).**
2. Non-manifest code lives inside the Flux tree: Go service source, Dockerfiles and test
   suites in Ruby, Python, Go and shell under `gitops/images/` and `gitops/monitoring/tests/`.
3. The cluster Kustomizations repeat themselves: 18 objects repeat `sourceRef`, `prune`,
   `wait` and `retryInterval`, and the same 3-line `readyExpr` CEL appears 15 times.
4. 5 charts still come from `HelmRepository` (VictoriaMetrics stack, metrics-server,
   trivy-operator, Loki, Alloy).
5. OpenTofu state is still local and unencrypted (IAC-01).

## 2. Comparison with the reference layouts

References: the Flux docs ["Ways of structuring your repositories"](https://fluxcd.io/flux/guides/repository-structure/)
and `fluxcd/flux2-kustomize-helm-example`; the Flux Operator docs (`ResourceSet`,
`FluxInstance`); `onedr0p/cluster-template` (root listing read 2026-12-21) and the five
home-ops repos from [`CLUSTER_AUDIT_2026-10.md`](CLUSTER_AUDIT_2026-10.md).

| Area | This repo | Flux reference example | home-ops / cluster-template | Assessment |
|---|---|---|---|---|
| Top level | `gitops/` (Flux), OpenTofu at the root, `modules/`, `scripts/`, `docs/` | `clusters/`, `infrastructure/`, `apps/`, `scripts/` at the root | `kubernetes/`, `talos/`, `bootstrap/`, templated from `cluster.toml` (makejinja) | Fine. One prefix dir for Flux plus an IaC root is a common hybrid. Renaming is cosmetic. |
| Cluster entrypoint | `gitops/clusters/taskflow/*.yaml`, one file per Flux Kustomization, plus `cluster-vars` | `clusters/<env>/{infrastructure,apps}.yaml` | `kubernetes/flux/cluster/ks.yaml`, plus a `ks.yaml` per app next to its manifests | Matches the Flux example. Repetitive (§4.2). |
| Controllers vs configs | `infrastructure/controllers` and `infrastructure/configs` | Same split | Per-namespace app dirs | Matches. |
| App layout | Layered: `apps/taskflow` (22 flat manifests), `platform/<app>`, `monitoring/{platform,app,logging}` | `apps/{base,production,staging}` | `apps/<namespace>/<app>/{ks.yaml,app/}` plus shared `components/` | Fine for one app. Co-locating `ks.yaml` pays off once there are many apps (§4.3). |
| Helm sources | 13 × `OCIRepository` + `chartRef`, 5 × `HelmRepository` | `OCIRepository` + `chartRef` for cert-manager | OCI where the chart publishes OCI | Mostly current (§4.2). |
| Flux install | Flux Operator `FluxInstance`, patched (tmpfs builds, PSA enforce, leader election) | `flux bootstrap` or Flux Operator | Flux Operator | Current. |
| Generated Kustomizations | Hand-written | Hand-written | Hand-written, defaults via patches | Possible: Flux Operator `ResourceSet` (§4.2). |
| Pre-Flux bootstrap | `scripts/bootstrap-foundation.sh` (Gateway API, Cilium, CoreDNS, Flux Operator from the GitOps chart pins) | n/a | `bootstrap/` with helmfile | Same idea. The script reuses the GitOps pins, which is good. |
| Secrets | SOPS + age, `*-secrets.yaml`, CI check that they are encrypted | SOPS | SOPS or External Secrets | Current. |
| Task runner | Makefile + mise for tools | n/a | mise for tools and tasks (`mise run …`) | Either is fine. Moving tasks to mise is optional (§4.1). |
| Git hooks / editor | None | None | `.lefthook.toml`, `.editorconfig`, `.shellcheckrc` | Gap (§4.1). |
| IaC layout | Root + 2 modules. **Before:** heredoc cloud-init, `null_resource`, no outputs or tests. **After:** see §3 | n/a | Talos config (talhelper) instead of Terraform | Now matches HashiCorp/OpenTofu module conventions. |
| IaC state | Local `terraform.tfstate` | n/a | n/a | Gap: IAC-01, encrypted remote state (§4.3). |
| Tests | Ruby, Python, Go and shell validators spread across `scripts/`, `gitops/monitoring/tests/` and `gitops/images/*/tests/`; kubeconform for every Flux path | `scripts/validate.sh` (kubeconform) | kubeconform / flux-local in CI | Thorough, but scattered (§4.1). |

## 3. Changed in this branch (OpenTofu)

Every change was checked so that it **does not change the next plan**:

| Change | Why | Verification |
|---|---|---|
| Cloud-init moved from a heredoc in `modules/proxmox/main.tf` to `modules/proxmox/templates/cloud-init.yaml.tftpl`, rendered with `templatefile()` | Keeps YAML out of HCL: the editor highlights it, the YAML is diffable, and `main.tf` drops from 436 to 139 lines | Old heredoc (from `HEAD`) and new template rendered with two input sets, one hostile (quotes, backslash, `${}` and `%{}` in the token, mirror on and off): **byte-identical**. The snippet resource sees no change. |
| `null_resource.fetch_kubeconfig` → built-in `terraform_data` with a `moved` block. `hashicorp/null` dropped from the module and the lock file | `null_resource` is superseded; one provider fewer to download and pin | Applied the old resource to a scratch state, then planned the new code: `has moved`, **0 to add, 0 to change, 0 to destroy**, and the provisioner did not run again. |
| `providers.tf` → `versions.tf` (the `terraform {}` block) + `providers.tf` (the provider config) at the root. Modules: `versions.tf`. Outputs moved to `outputs.tf` | Standard module file layout (`main/variables/outputs/versions`) | `tofu validate`, `tflint --recursive` clean. |
| Root `outputs.tf`: `node_ip`, `vm_id`, `kubeconfig_path`. README uses `export KUBECONFIG="$(tofu output -raw kubeconfig_path)"` | The root exposed nothing; scripts had to know the path | `tofu test` asserts the output. |
| `tests/inputs.tftest.hcl` (root input validation) and `modules/proxmox/tests/cloud_init.tftest.hcl` (rendered snippet: k3s pin, JSON-escaped token, tls-san, mirror, valid YAML). Plan-only, mocked Proxmox provider, no credentials. `make test` and a CI step | Native `tofu test` is now the standard way to test modules | 5/5 pass. Mutation check: un-escaping the token in the template fails `renders_k3s_config`. |
| Cloud-init references (`check-observability-config.rb`, runbooks, Renovate rule text, backlog) now point at the template | The content moved | `check-observability-config.rb`: 18 runs, 0 failures (under a UTF-8 locale, as in CI). |

**One-time note for the operator:** the first `tofu init` on a checkout that still has the
old state writes `hashicorp/null` back into `.terraform.lock.hcl`, because the state still
references `null_resource`. After the next `tofu apply` (which only records the move), it
drops out again. Discard that lock-file diff; don't commit it.

## 4. Recommendations (not done), by risk

### 4.1 Repository only (no effect on the cluster)

- **Move non-manifest code out of `gitops/`:** `gitops/images/` → `images/` (or
  `containers/`), and `gitops/monitoring/tests/` and `gitops/images/*/tests/` → `tests/`
  (next to the new OpenTofu `tests/`). Flux then fetches only manifests. What has to move
  with it: the CI `paths:` filters in the build and validate workflows, the Dockerfile
  regex manager and `managerFilePatterns` in `.github/renovate.json`, and the runbooks.
  Image signing is unaffected: the Kyverno `ImageValidatingPolicy` pins the keyless
  identity to `.github/workflows/publish-image.yaml@refs/heads/main`, not to a source path.
- **One entrypoint for all checks:** `make check` (or `mise run check`) that runs
  `validate-gitops.sh`, the Ruby/Python/Go validators and `tofu test`, so local runs match CI.
- **Hygiene that the reference repos carry:** `.editorconfig`; a `lefthook` (or
  pre-commit) config running `tofu fmt`, `check-sops-secrets.rb` and yamllint before a
  commit (this catches an unencrypted secret before it is pushed, not only in CI);
  `.github/CODEOWNERS`. Optionally move the Makefile targets to `[tasks]` in `mise.toml`,
  as cluster-template did. This is a taste call: the Makefile works and is documented.

### 4.2 Flux, the rendered output should stay identical

Verify each with `kustomize build gitops/clusters/taskflow` before and after (the diff
must be empty) and `scripts/validate-gitops.sh`.

- **Deduplicate the cluster Kustomizations.** Two options:
  - *Kustomize `patches`* in `gitops/clusters/taskflow/kustomization.yaml`, targeting
    `kind: Kustomization` (group `kustomize.toolkit.fluxcd.io`), for `sourceRef`, `prune`,
    `wait` and `retryInterval`. Keep `decryption` and `postBuild` explicit: substitution
    must stay off for paths that hold Grafana `${...}` text, and `scripts/flux-postbuild.rb`
    reads `postBuild` from these files.
  - *Flux Operator `ResourceSet`* with one input per layer (name, path, interval,
    timeout, dependencies, flags such as `sops` and `vars`). The `readyExpr` "applied once"
    check is written once in the template instead of 15 times. Cost: the dependency graph
    moves into template inputs, and the validators that grep `^  path:` must read the
    `ResourceSet` instead.
- **Finish the OCI migration** for the 5 `HelmRepository` charts, one PR per chart, at the
  same chart version. Each one triggers a Helm upgrade with no chart change. Not verified
  here: whether each upstream publishes an OCI chart (check the chart's README or
  registry first).
- **`.sourceignore`** at the repo root (as the Flux example has) to keep `docs/`,
  `modules/`, `tests/`, `*.tf` and image sources out of the source artifact. That shrinks
  what kustomize-controller unpacks into its tmpfs on every reconcile. Before excluding a
  path, check that no Flux path reaches it.

### 4.3 Moves that need a staged rollout

- **Co-locate each app's Flux Kustomization** (`<area>/<app>/ks.yaml` + `app/`, the
  home-ops pattern). Adding an app then touches one directory instead of two. Worth it
  only if the number of apps grows; with one application and ~15 platform components the
  current layered layout is easier to follow.
- **Moving `gitops/clusters/taskflow`** changes `FluxInstance.spec.sync.path`, which is
  reconciled *from* that path. Roll it out in two steps: add the new tree and switch
  `sync.path`, then delete the old tree once `flux get ks flux-system` reports the new path.
  Moving any other path only changes the `spec.path` of a Kustomization that keeps its name,
  so its inventory and objects stay the same and nothing is pruned.
- **OpenTofu state (IAC-01).** Moving to a backend (an S3-compatible bucket or the `pg`
  backend) with OpenTofu's native state encryption removes the plaintext k3s token from
  the laptop disk (SEC-29). If the IaC root is ever moved to a subdirectory (`infra/` or
  `opentofu/`), do it in the same change: `tofu init -migrate-state` moves the state
  once, and the user's `terraform.tfvars` and `kubeconfig_path` move with it.

### 4.4 Not recommended

- Renaming `gitops/` → `kubernetes/`: cosmetic, and it touches everything listed in §1.
- Base/overlay (`apps/base`, `apps/production`) or Terragrunt: there is one cluster and
  one environment. Overlays would add indirection with nothing to vary.
- Templating the repo from a config file (cluster-template's makejinja): it fits a
  starter template, not a single hand-maintained cluster.
