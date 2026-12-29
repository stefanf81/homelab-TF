#!/usr/bin/env bash
# The step functions are called through step(), which shellcheck cannot follow.
# shellcheck disable=SC2329
# Run the repository's CI checks locally, with the same commands as the workflows.
#
#   make check                 everything that needs no Docker and no credentials
#   make check-full            plus the Docker-backed suites (WAF ConfigMaps and
#                              dashboards against real Loki/VictoriaMetrics/Alloy, WAF
#                              behaviour, zizmor) and the Renovate config validator (npx)
#   SKIP=tflint,go make check  skip named steps (they are listed as SKIP, never hidden)
#   scripts/check.sh [--full] --list   print the step names
#
# Every step runs; the summary lists each one and the exit status is non-zero if any
# failed. A missing tool fails its step with the tool's name: `mise install` provides
# most of them (mise.toml); ruby, python3 with PyYAML, go, docker and node
# come from the system, as on the CI runners (node: the version Renovate requires).
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 1

full=0
list=
for arg in "$@"; do
  case "$arg" in
    --full) full=1 ;;
    --list) list=1 ;;
    *) echo "usage: $0 [--full] [--list]" >&2; exit 2 ;;
  esac
done

# Ruby reads the dashboards and docs as UTF-8 regardless of the shell's locale.
export LC_ALL="${LC_ALL:-C.UTF-8}"
# The Go modules name their toolchain version; let go fetch it if the local one is older.
export GOTOOLCHAIN="${GOTOOLCHAIN:-auto}"
# OpenTofu: same provider cache as the Makefile.
export TF_PLUGIN_CACHE_DIR="${TF_PLUGIN_CACHE_DIR:-$HOME/.cache/opentofu/plugins}"
mkdir -p "$TF_PLUGIN_CACHE_DIR"

skip=",${SKIP:-},"
results=()
failed=0
log="$(mktemp -d)"
trap 'rm -rf "$log"' EXIT

# step <name> <required tools, comma-separated or -> <command...>
step() {
  local name=$1 tools=$2; shift 2
  if [ -n "${list:-}" ]; then echo "$name"; return; fi
  if [[ "$skip" == *",$name,"* ]]; then results+=("SKIP $name"); return; fi
  local t missing=()
  if [ "$tools" != "-" ]; then
    IFS=, read -ra need <<< "$tools"
    for t in "${need[@]}"; do command -v "$t" >/dev/null 2>&1 || missing+=("$t"); done
  fi
  if [ "${#missing[@]}" -gt 0 ]; then
    results+=("FAIL $name (missing: ${missing[*]}; install it or SKIP=$name)")
    failed=1; return
  fi
  printf '== %s\n' "$name"
  local start=$SECONDS
  if "$@" > "$log/$name" 2>&1; then
    results+=("PASS $name ($((SECONDS - start))s)")
  else
    tail -n 30 "$log/$name" | sed 's/^/   | /'
    results+=("FAIL $name ($((SECONDS - start))s)")
    failed=1
  fi
}

# Helpers for steps that are more than one command.
tofu_validate() { tofu init -backend=false -input=false >/dev/null && tofu validate; }
tofu_tests() {
  tofu test &&
    tofu -chdir=modules/proxmox init -backend=false -input=false >/dev/null &&
    tofu -chdir=modules/proxmox test
}
# A temporary directory with a space, as in CI: the script sources paths it generates.
bootstrap_dry_run() { mkdir -p "$log/boot strap" && TMPDIR="$log/boot strap" scripts/bootstrap-foundation.sh --dry-run; }
go_abuseipdb() { (cd images/abuseipdb-sync && go vet ./... && go test -race ./...); }
# The validate-configs.sh steps that need no Docker (tests/monitoring/README.md).
# A subshell without LOKI_URL: with it, the validators would query that Loki, and the
# tests would push fixture logs to it.
monitoring_offline() (
  unset LOKI_URL
  m=tests/monitoring
  ruby "$m"/validate-dashboards.rb gitops/monitoring/*/dashboards/*.json &&
    ruby "$m"/validate-dashboards-test.rb &&
    ruby "$m"/validate-dashboard-versions.rb "$PWD" &&
    ruby "$m"/validate-dashboard-versions-test.rb &&
    ruby "$m"/validate-dashboard-provisioning.rb "$PWD" &&
    ruby "$m"/validate-monitoring-configs.rb &&
    ruby "$m"/validate-startup-scope.rb &&
    # Absolute paths, as validate-configs.sh passes them (a relative script path once hid a bug).
    ruby "$PWD/$m/validate-loki-version.rb" "$PWD/gitops/monitoring/logging/loki-release.yaml" "$PWD/gitops/monitoring/logging/repositories.yaml" &&
    (cd "$m"/query-parse && go test ./...)
)
actionlint_step() {
  # CI fails without shellcheck: actionlint would silently skip the run: scripts.
  actionlint -shellcheck "$(command -v shellcheck)"
}
zizmor_step() {
  local image
  image="$(sed -n 's/^ *ZIZMOR_IMAGE: *"\(.*\)"$/\1/p' .github/workflows/validate-workflows.yaml)"
  # --offline: no GitHub token locally; CI also runs the online audits.
  docker run --rm --volume "$PWD:/repo:ro" --workdir /repo "$image" --offline .
}
# validate-opentofu.yaml
step tofu-fmt       tofu                tofu fmt -check -recursive
step tofu-validate  tofu                tofu_validate
step tofu-test      tofu                tofu_tests
step tflint         tflint              tflint --recursive --format compact
# validate-gitops.yaml
step gitops-schemas kubectl,kubeconform,ruby scripts/validate-gitops.sh
step sourceignore   kubectl             scripts/check-sourceignore.sh
step bootstrap      helm,kubectl,ruby   bootstrap_dry_run
step pg-restore     -                   tests/postgres/restore-test.sh
step pg-apply-roles ruby                bash tests/postgres/apply-roles-test.sh
step kubeconfig     make,jq             bash tests/kubeconfig-test.sh
step observability  ruby                ruby scripts/check-observability-config.rb
step sops           ruby                ruby scripts/check-sops-secrets.rb
step staged-yaml    ruby                ruby tests/staged-validators-test.rb
step jwt-key-format ruby                ruby tests/taskflow-jwt-keys-test.rb
step postgres-major ruby                ruby scripts/check-postgres-major.rb
step tool-versions  -                   scripts/check-tool-versions.sh
# build-abuseipdb-sync.yaml (tests only)
step go-abuseipdb   go                  go_abuseipdb
# validate-workflows.yaml (actionlint)
step actionlint     actionlint,shellcheck actionlint_step
if [ "$full" -eq 0 ]; then
  # validate-waf-config.yaml without the Docker-backed parts
  step monitoring   ruby,go,helm        monitoring_offline
else
  # validate-waf-config.yaml, validate-waf-behaviour.yaml, the zizmor job, validate-renovate.yaml
  step waf-config   docker,go,helm,ruby,python3 images/taskflow-caddy-coraza/tests/validate-configs.sh
  step waf-behaviour docker,python3     images/taskflow-caddy-coraza/tests/run-tests.sh
  step zizmor       docker              zizmor_step
  step renovate     node,npx            bash scripts/validate-renovate.sh
fi

[ -n "${list:-}" ] && exit 0
echo
echo "== summary"
printf '%s\n' "${results[@]}"
[ "$full" -eq 1 ] || echo "(Docker-backed suites not run: make check-full)"
exit "$failed"
