#!/usr/bin/env bash
# Apply scripts/postgres/roles.sql (SEC-03) and verify it after Flyway has run.
#
# The three passwords come from the SOPS Secret file that the workloads also read
# (gitops/apps/taskflow/taskflow-db-roles-secrets.yaml), so the database and the
# Kubernetes Secrets always agree. They travel as psql \set lines on stdin: never in
# argv, the environment of a process on the node, or a file on disk.
#
# Usage:
#   scripts/postgres/apply-roles.sh                 # live: kubectl exec into deploy/postgres-db
#   scripts/postgres/apply-roles.sh --bootstrap     # empty database, before Flyway
#   scripts/postgres/apply-roles.sh -- docker exec -i pg psql -X -U postgres -d taskflow
#
# Needs: sops with the age key (SOPS_AGE_KEY_FILE), ruby, kubectl or docker.
# Take a dump first (docs/SEC03_DB_ROLES.md); roles.sql is idempotent, re-running
# it rotates the passwords to whatever the Secret file holds.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

bootstrap=false
if [[ ${1:-} == --bootstrap ]]; then
  bootstrap=true
  shift
fi

if [[ ${1:-} == -- && $# -gt 1 ]]; then
  shift
  psql_command=("$@")
elif [[ $# -ne 0 ]]; then
  echo "Usage: $0 [--bootstrap] [-- COMMAND [ARG...]]" >&2
  exit 2
elif [[ -n ${PSQL:-} ]]; then
  # Compatibility with single-line, whitespace-delimited PSQL settings.
  # Use -- for arguments containing spaces or for literal quoting.
  read -r -a psql_command <<< "$PSQL"
  if [[ ${#psql_command[@]} -eq 0 ]]; then
    echo "PSQL must name a command" >&2
    exit 2
  fi
else
  psql_command=(kubectl --kubeconfig "${KUBECONFIG:-$PWD/kubeconfig.yaml}"
                -n taskflow exec -i deploy/postgres-db -c postgres -- psql -X -U postgres -d taskflow)
fi

SECRETS=gitops/apps/taskflow/taskflow-db-roles-secrets.yaml

# $stdin and the other expressions below belong to Ruby.
# shellcheck disable=SC2016
vars="$(sops -d "$SECRETS" | ruby -ryaml -e '
  want = { "taskflow-db-migrator" => "migrator_password", "taskflow-db-app" => "app_password",
           "taskflow-db-exporter" => "exporter_password" }
  YAML.load_stream($stdin.read).compact.each do |doc|
    var = want.delete(doc.dig("metadata", "name")) or next
    pw = doc.dig("stringData", "password").to_s
    abort "#{var}: password must be 24+ chars of [A-Za-z0-9]" unless pw.match?(/\A[A-Za-z0-9]{24,}\z/)
    puts "\\set #{var} #{pw}"
  end
  abort "missing Secret(s): #{want.keys.join(", ")}" unless want.empty?
')"

{
  printf '\\set bootstrap_roles %s\n%s\n' "$bootstrap" "$vars"
  cat scripts/postgres/roles.sql
  if [[ $bootstrap == false ]]; then
    cat scripts/postgres/verify-roles.sql
  fi
} | "${psql_command[@]}"
