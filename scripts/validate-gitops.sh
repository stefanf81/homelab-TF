#!/usr/bin/env bash
# Render every path a Flux Kustomization reconciles and schema-validate the output.
#
# Mirrors what kustomize-controller does (build the path, apply the result), so a
# broken kustomization.yaml, a missing resource file or an invalid manifest fails
# here instead of after the merge. Flux and cert-manager CRDs are validated against
# the community CRD catalog; kinds without a schema are skipped, not failed.
# Validation is strict (unknown fields fail, e.g. a misspelt key that the API server
# would silently drop) against the Kubernetes version kubectl is pinned to in
# mise.toml (kept on the k3s minor by check-tool-versions.sh). Schemas are cached
# for the whole run (KUBECONFORM_CACHE to keep them across runs).
# RenovateJob is skipped explicitly: the catalog schema lags the operator and rejects
# spec.renovateConfig, which the deployed operator version accepts.
#
# Needs: kubectl (the version pinned in mise.toml), kubeconform and ruby.
# Usage: scripts/validate-gitops.sh [path ...]   (default: all Flux Kustomization paths)
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

if [ "$#" -gt 0 ]; then
  paths=("$@")
else
  # Cluster root plus every spec.path referenced from it.
  # Avoid Bash 4+ `mapfile` so stock macOS `/bin/bash` (3.2) works too.
  paths=()
  while IFS= read -r line; do
    [ -n "$line" ] && paths+=("$line")
  done < <(
    { echo "gitops/clusters/taskflow"
      grep -h '^  path:' gitops/clusters/taskflow/*.yaml | sed 's|^  path: *\./||'; } | sort -u
  )
fi

# CRD schemas from the community catalog, pinned to a commit so upstream changes
# cannot change results without a change here. Bump deliberately.
CRD_CATALOG_REF=49729e49e8f062933e3716a26540d41b0cd0856c

# Core schemas for the cluster's Kubernetes version (CI exports KUBECTL_VERSION from
# scripts/tool-versions.sh; read it from mise.toml otherwise).
K8S_VERSION="${KUBECTL_VERSION:-$(scripts/tool-versions.sh | sed -n 's/^KUBECTL_VERSION=//p')}"
[ -n "$K8S_VERSION" ] || { echo "cannot determine the Kubernetes version from mise.toml" >&2; exit 1; }

# Use the same embedded Kustomize as CI, even when standalone kustomize is installed.
client="$(kubectl version --client --output=yaml | ruby -ryaml -e '
  version = YAML.safe_load(STDIN.read)
  puts [version.fetch("clientVersion").fetch("gitVersion"), version.fetch("kustomizeVersion")].join(" ")
')"
read -r actual kustomize_version <<< "$client"
if [ "$actual" != "v$K8S_VERSION" ]; then
  echo "Expected kubectl v$K8S_VERSION, got $actual. Run with the pinned kubectl (mise exec kubectl -- make validate-gitops)." >&2
  exit 1
fi
echo "Rendering with kubectl $actual (Kustomize $kustomize_version)"

# One schema download per kind for the whole run instead of one per path.
if [ -n "${KUBECONFORM_CACHE:-}" ]; then
  schema_cache="$KUBECONFORM_CACHE"
  mkdir -p "$schema_cache"
else
  schema_cache="$(mktemp -d)"
  trap 'rm -rf "$schema_cache"' EXIT
fi

# Flux applies a path without kustomization.yaml by generating one over every
# manifest below it; approximate that by concatenating them.
render() {
  if [ -f "$1/kustomization.yaml" ]; then
    kubectl kustomize "$1"
  else
    find "$1" -type f \( -name '*.yaml' -o -name '*.yml' \) | sort | while read -r f; do
      echo '---'; cat "$f"
    done
  fi
}

fail=0

# Named readyExpr values (gitops/clusters/taskflow/ready-expressions.yaml) must all be
# replaced. One left in the build means its Kustomization is missing from the
# replacement targets in that directory's kustomization.yaml, and Flux would read the
# name as a CEL expression.
root="$(kubectl kustomize gitops/clusters/taskflow)"
if ! ruby -ryaml -e '
  aliases = YAML.safe_load(File.read(ARGV.fetch(0))).fetch("data")
  # kubectl kustomize emits unindented --- separators between resources.
  unresolved = STDIN.read.split(/^---[ \t]*\r?\n/).flat_map do |resource|
    doc = YAML.safe_load(resource)
    next [] unless doc&.dig("kind") == "Kustomization" &&
                   doc.fetch("apiVersion").start_with?("kustomize.toolkit.fluxcd.io/")

    Array(doc.dig("spec", "dependsOn")).map do |dep|
      expression = dep["readyExpr"]
      next unless aliases.key?(expression)

      "#{doc.dig("metadata", "name")} -> #{dep["name"]}: #{expression}"
    end.compact
  end
  unless unresolved.empty?
    abort "UNREPLACED readyExpr names in gitops/clusters/taskflow (add missing replacement targets):\n#{unresolved.join("\n")}"
  end
' gitops/clusters/taskflow/ready-expressions.yaml <<< "$root"; then
  fail=1
fi

for p in "${paths[@]}"; do
  if [ ! -d "$p" ]; then
    echo "MISSING $p (referenced by a Flux Kustomization)" >&2
    fail=1
    continue
  fi
  echo "CHECK $p"
  # flux-postbuild.rb applies cluster-vars substitution exactly when the path's Flux
  # Kustomization declares it, and fails on undefined or unsubstituted variables.
  # flux-postbuild.rb also drops the `sops:` metadata block where Flux decrypts, so
  # -strict sees what Flux applies.
  if ! { render "$p" | ruby scripts/flux-postbuild.rb "$p" | kubeconform \
      -strict -kubernetes-version "$K8S_VERSION" -cache "$schema_cache" \
      -summary -ignore-missing-schemas \
      -skip RenovateJob \
      -schema-location default \
      -schema-location "https://raw.githubusercontent.com/datreeio/CRDs-catalog/${CRD_CATALOG_REF}/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
      -; }; then
    fail=1
  fi
done

exit "$fail"
