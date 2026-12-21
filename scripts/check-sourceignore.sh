#!/usr/bin/env bash
# Prove that .sourceignore leaves Flux everything it applies.
#
# source-controller archives the repository minus .sourceignore (gitignore syntax),
# and kustomize-controller builds each Kustomization path from that archive. This
# copies the tracked files that survive .sourceignore (git's own matcher) into a
# temporary tree, builds the cluster root and every spec.path in both trees, and
# fails unless each build is byte-identical. A path whose kustomization.yaml reads
# an excluded file fails to build in the filtered tree.
#
# Needs: kubectl (embedded Kustomize) or kustomize.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

if command -v kustomize >/dev/null 2>&1; then
  build() { kustomize build "$1"; }
else
  build() { kubectl kustomize "$1"; }
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

ignored="$tmp/ignored"
git ls-files -c -i --exclude-from=.sourceignore > "$ignored"
kept=0
while IFS= read -r f; do
  mkdir -p "$tmp/artifact/$(dirname "$f")"
  cp "$f" "$tmp/artifact/$f"
  kept=$((kept + 1))
done < <(git ls-files -c | grep -v -x -F -f "$ignored")

paths=()
while IFS= read -r line; do
  [ -n "$line" ] && paths+=("$line")
done < <(
  { echo "gitops/clusters/taskflow"
    grep -h '^  path:' gitops/clusters/taskflow/*.yaml | sed 's|^  path: *\./||'; } | sort -u
)

fail=0
for p in "${paths[@]}"; do
  if ! build "$p" > "$tmp/full.yaml" 2>"$tmp/err"; then
    echo "FAIL $p does not build in the checkout: $(head -1 "$tmp/err")" >&2
    fail=1; continue
  fi
  if ! (cd "$tmp/artifact" && build "$p") > "$tmp/filtered.yaml" 2>"$tmp/err"; then
    echo "FAIL $p does not build from the artifact (.sourceignore excludes a file it needs): $(head -1 "$tmp/err")" >&2
    fail=1; continue
  fi
  if ! cmp -s "$tmp/full.yaml" "$tmp/filtered.yaml"; then
    echo "FAIL $p renders differently from the artifact" >&2
    fail=1
  fi
done

[ "$fail" -eq 0 ] && echo "OK ${#paths[@]} Flux paths render identically from the artifact ($kept of $(git ls-files -c | wc -l | tr -d ' ') files kept)"
exit "$fail"
