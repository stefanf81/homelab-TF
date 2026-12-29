#!/usr/bin/env bash
# Runs the real Alloy image, with the processing blocks from alloy-release.yaml, over
# fixture WAF logs and checks the logs-to-metrics series the dashboards read:
# exact request/rate-limit/audit/detection counts, the duration histogram, and that
# no pod, file or client data leaks into metric labels. It also checks what Alloy
# writes to Loki: credential redaction on audit records, Coraza's per-rule lines and
# access records (headers, query keys, Coraza matched data, Coraza's \u0026 and %q
# escaping), the removal of the per-message URI copies that keeps a ~19 KB padded
# URI under Loki's 256 KB line limit, and bounded method/rule_id labels. Needs docker,
# ruby, python3 and a disposable Loki (LOKI_URL), which receives the redacted fixture
# logs (use a fresh one after changing the pipeline: stored records are checked too).
# Set ALLOY_LOKI_URL if Alloy needs a different base URL on LOKI_DOCKER_NETWORK.
#
# ALLOY_IMAGE is pinned to the app version of the Alloy Helm chart in
# gitops/monitoring/logging/alloy-release.yaml;
# bump both together. The release sets `alloy.stabilityLevel: experimental` (the
# loki.write WAL needs it since v1.21), so the test passes the same flag.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${REPO_ROOT:-$(cd "$HERE/../.." && pwd)}"
RELEASE="${ALLOY_RELEASE:-$REPO_ROOT/gitops/monitoring/logging/alloy-release.yaml}"
REPOSITORIES="${ALLOY_REPOSITORIES:-$REPO_ROOT/gitops/monitoring/logging/repositories.yaml}"
resolve_alloy_image() {
  ruby -r"$HERE/chart_source.rb" -e '
    _, docs = ChartSource.render(ARGV[0], ARGV[1], name: "alloy", namespace: "monitoring")
    dep = docs.find { |d| %w[Deployment DaemonSet StatefulSet].include?(d["kind"]) && d.dig("metadata", "name") == "alloy" }
    c = dep.dig("spec", "template", "spec", "containers").find { |x| x["name"] == "alloy" }
    print c.fetch("image")
  ' "$RELEASE" "$REPOSITORIES"
}
ALLOY_IMAGE="${ALLOY_IMAGE:-$(resolve_alloy_image)}"
: "${LOKI_URL:?LOKI_URL must point at a reachable Loki}"

tmp="$(mktemp -d)"
alloy_container=""
cleanup() {
  if [[ -n "$alloy_container" ]]; then
    docker rm -f "$alloy_container" >/dev/null 2>&1 || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT
mkdir -p "$tmp/logs"

echo "== testing Alloy logs-to-metrics with $ALLOY_IMAGE"
python3 "$HERE/validate-alloy-metrics-fixtures.py" "$tmp/logs" "$tmp/truth.json"
ruby "$HERE/validate-alloy-metrics-config.rb" "$RELEASE" "$tmp/config.alloy" \
  "${ALLOY_LOKI_URL:-$LOKI_URL}/loki/api/v1/push" "$tmp/truth.json"
chmod -R a+rX "$tmp"

alloy_container="$(docker run -d --network "${LOKI_DOCKER_NETWORK:-bridge}" \
  --publish "127.0.0.1:${ALLOY_PORT:-}:12345" \
  -v "$tmp/config.alloy:/etc/alloy/config.alloy:ro" -v "$tmp/logs:/logs:ro" \
  "$ALLOY_IMAGE" run --stability.level=experimental --server.http.listen-addr="0.0.0.0:12345" \
  --storage.path=/tmp/alloy /etc/alloy/config.alloy)"
alloy_port="$(docker inspect --format '{{(index (index .NetworkSettings.Ports "12345/tcp") 0).HostPort}}' "$alloy_container")"

if ! python3 "$HERE/validate-alloy-metrics-check.py" "$tmp/truth.json" "http://127.0.0.1:$alloy_port/metrics"; then
  docker logs "$alloy_container" >&2 || true
  exit 1
fi
if ! python3 "$HERE/validate-alloy-logs-check.py" "$tmp/truth.json" "$LOKI_URL"; then
  docker logs "$alloy_container" >&2 || true
  exit 1
fi
echo "Alloy logs-to-metrics checks passed"
