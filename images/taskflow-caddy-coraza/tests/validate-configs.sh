#!/usr/bin/env bash
#
# Validate the WAF ConfigMaps and Grafana dashboards exactly as Git ships them.
#
# Unlike the identity/rate-limit suite, no Caddy configuration is substituted: the real
# trusted_proxies list, rate-limit zones and Coraza exclusions are validated,
# which is what ConfigMap-only changes need in CI (they do not trigger the image
# build workflow).
#
# Usage: [IMAGE=<ref>] [LOKI_IMAGE=<ref>] validate-configs.sh
# Without IMAGE each WAF config is validated with the image its own Deployment
# pins.
#
# Requires: docker, go, helm, ruby, python3, and kubectl (with embedded Kustomize).

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../../.." && pwd)"
MON_TESTS="$REPO_ROOT/tests/monitoring"
WAF_DIR="$REPO_ROOT/gitops/apps/taskflow"
LOKI_RELEASE="$REPO_ROOT/gitops/monitoring/logging/loki-release.yaml"
LOKI_REPOSITORIES="$REPO_ROOT/gitops/monitoring/logging/repositories.yaml"

for tool in docker go helm ruby python3 kubectl; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "required tool not found: $tool" >&2
    exit 1
  }
done

# Every custom Grafana dashboard ships as a standalone JSON file next to the
# configMapGenerator that wraps it (see the SOURCE.md in each directory).
shopt -s nullglob
DASHBOARDS=("$REPO_ROOT"/gitops/monitoring/logging/dashboards/*.json "$REPO_ROOT"/gitops/monitoring/app/dashboards/*.json)
shopt -u nullglob
if ((${#DASHBOARDS[@]} == 0)); then
  echo "no dashboard JSON files found under gitops/monitoring/*/dashboards" >&2
  exit 1
fi

echo "== validating Grafana dashboard structure"
env -u LOKI_URL ruby "$MON_TESTS/validate-dashboards.rb" "${DASHBOARDS[@]}"

echo "== checking upstream versions named in the dashboard docs against the pins"
ruby "$MON_TESTS/validate-dashboard-versions.rb" "$REPO_ROOT"

echo "== validating dashboard provisioning (Kustomize render)"
ruby "$MON_TESTS/validate-dashboard-provisioning.rb" "$REPO_ROOT"

echo "== validating pinned Helm renders and monitoring safety guards"
ruby "$MON_TESTS/validate-monitoring-configs.rb"

echo "== validating scan scope and nginx startup with DNS unavailable"
python3 "$MON_TESTS/validate-nginx-dns-startup.py"

echo "== validating Alloy log discovery and namespace RBAC"
python3 "$MON_TESTS/validate-alloy-discovery.py"

echo "== testing WAF dashboard MetricsQL against disposable VictoriaMetrics"
python3 "$MON_TESTS/validate-waf-dashboard-metrics.py"

echo "== resolving deployed Loki version from its Helm release/repository"
EXPECTED_LOKI_VERSION="$(ruby "$MON_TESTS/validate-loki-version.rb" "$LOKI_RELEASE" "$LOKI_REPOSITORIES")"
export EXPECTED_LOKI_VERSION
# loki-test-image: tracked by the dedicated regex manager in .github/renovate.json
LOKI_TEST_IMAGE="grafana/loki:3.7.11@sha256:4c86f2ad5003304c8da84d29da2279b04eb999d716f8089c88e4fa4a44b0781e"
LOKI_IMAGE="${LOKI_IMAGE:-$LOKI_TEST_IMAGE}"
# Even an overridden/digest-pinned image must report the deployed version.
# ALLOW_LOKI_VERSION_MISMATCH=1 explicitly permits migration testing.

# Offline parse of every dashboard query with the Loki and MetricsQL parser
# modules pinned in query-parse/go.mod (no Docker or cluster). The Loki module
# must match the deployed release's major.minor; patch drift is reported only,
# as for the dashboard version mentions.
echo "== parsing dashboard queries with the pinned LogQL and MetricsQL parsers"
(
  cd "$MON_TESTS/query-parse"
  go test ./...
  parser_loki="$(go run . -print-versions | awk '$1 == "loki" { sub(/^v/, "", $2); print $2 }')"
  if [[ "${parser_loki%.*}" != "${EXPECTED_LOKI_VERSION%.*}" ]]; then
    if [[ "${ALLOW_LOKI_VERSION_MISMATCH:-}" == "1" ]]; then
      echo "  WARN query-parse uses Loki $parser_loki, deployed is $EXPECTED_LOKI_VERSION (ALLOW_LOKI_VERSION_MISMATCH=1)"
    else
      echo "query-parse/go.mod pins Loki $parser_loki, but $EXPECTED_LOKI_VERSION is deployed; update the require and the replace lines copied from Loki's go.mod" >&2
      exit 1
    fi
  elif [[ "$parser_loki" != "$EXPECTED_LOKI_VERSION" ]]; then
    echo "  note: query-parse uses Loki $parser_loki, deployed is $EXPECTED_LOKI_VERSION (patch drift allowed)"
  fi
  go run . "${DASHBOARDS[@]}"
)

cm_key() { # <file> <key>
  ruby -ryaml -e '
    cm = YAML.load_stream(File.read(ARGV[0])).compact.find { |d| d["kind"] == "ConfigMap" }
    print cm.fetch("data").fetch(ARGV[1])
  ' "$1" "$2"
}

deployment_image() { # <file>
  ruby -ryaml -e '
    dep = YAML.load_stream(File.read(ARGV[0])).compact.find { |d| d["kind"] == "Deployment" }
    print dep.dig("spec", "template", "spec", "containers", 0, "image")
  ' "$1"
}


tmp="$(mktemp -d)"
loki_container=""
loki_network=""
cleanup() {
  if [[ -n "$loki_container" ]]; then
    docker rm -f "$loki_container" >/dev/null 2>&1 || true
  fi
  if [[ -n "$loki_network" ]]; then
    docker network rm "$loki_network" >/dev/null 2>&1 || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

for waf in frontend backend; do
  mkdir -p "$tmp/$waf/caddy" "$tmp/$waf/coraza"
  cm_key "$WAF_DIR/$waf-waf.yaml" Caddyfile > "$tmp/$waf/caddy/Caddyfile"
  cm_key "$WAF_DIR/$waf-waf.yaml" rate-limit.conf > "$tmp/$waf/caddy/rate-limit.conf"
  cm_key "$WAF_DIR/$waf-waf.yaml" "$waf-exclusions.conf" > "$tmp/$waf/coraza/$waf-exclusions.conf"

  waf_image="${IMAGE:-$(deployment_image "$WAF_DIR/$waf-waf.yaml")}"
  echo "== validating $waf WAF config (as shipped) with $waf_image"
  docker run --rm --platform linux/amd64 \
    -v "$tmp/$waf/caddy:/etc/caddy:ro" -v "$tmp/$waf/coraza:/etc/coraza:ro" \
    "$waf_image" validate --config /etc/caddy/Caddyfile --adapter caddyfile
done

echo "== validating LogQL with $LOKI_IMAGE"
loki_network="$(docker network create "taskflow-monitoring-${tmp##*/}")"
loki_container="$(docker run -d --rm --network "$loki_network" --network-alias loki --publish 127.0.0.1::3100 \
  -v "$MON_TESTS/loki-validation.yaml:/etc/loki/validation.yaml:ro" \
  "$LOKI_IMAGE" -config.file=/etc/loki/validation.yaml)"
loki_port="$(docker inspect --format '{{(index (index .NetworkSettings.Ports "3100/tcp") 0).HostPort}}' "$loki_container")"
export LOKI_URL="http://127.0.0.1:$loki_port"
if ! ruby "$MON_TESTS/validate-dashboards.rb" "${DASHBOARDS[@]}"; then
  docker logs "$loki_container" >&2
  exit 1
fi

echo "== testing dashboard validation guards"
ruby "$MON_TESTS/validate-dashboards-test.rb"
ruby "$MON_TESTS/validate-dashboard-versions-test.rb"

# Host checks use the published port; Alloy writes directly over the bridge.
LOKI_DOCKER_NETWORK="$loki_network" ALLOY_LOKI_URL="http://loki:3100" \
  "$MON_TESTS/validate-alloy-metrics.sh"

echo "all config validations passed"
