#!/usr/bin/env bash
# Validate the config and custom versioning with the Renovate version used by the job.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

version="$(sed -n 's|^  image: renovate/renovate:\([0-9][0-9.]*\)@sha256:.*|\1|p' gitops/platform/renovate/job/renovate-job.yaml)"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Cannot read the Renovate version from renovate-job.yaml" >&2; exit 1; }
echo "Renovate $version on Node $(node --version)"
# Resolve the validator inside the npm command, where the pinned package is on PATH.
# shellcheck disable=SC2016
npm_config_engine_strict=true npx --yes --package "renovate@$version" -c '
  renovate-config-validator --strict .github/renovate.json &&
    node tests/renovate/image-versioning.mjs "$(command -v renovate-config-validator)"
'
