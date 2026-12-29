#!/usr/bin/env bash
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/sops" <<'STUB'
#!/usr/bin/env bash
for role in migrator app exporter; do
  printf -- '---\nmetadata:\n  name: taskflow-db-%s\nstringData:\n  password: fakePlaceholder1234567890\n' "$role"
done
STUB
cat > "$tmp/kubectl" <<'STUB'
#!/usr/bin/env bash
set -eu
[[ $1 == --kubeconfig && $2 == "$KUBECONFIG" && $3 == -n && $4 == taskflow ]]
cat > "$SQL"
STUB
cat > "$tmp/psql command" <<'STUB'
#!/usr/bin/env bash
set -eu
[[ $# == 2 && $1 == 'db name' && $2 == '*' ]]
cat > "$SQL"
STUB
chmod +x "$tmp/sops" "$tmp/kubectl" "$tmp/psql command"
export PATH="$tmp:$PATH" KUBECONFIG="$tmp/a kubeconfig.yaml" SQL="$tmp/received.sql"
unset PSQL
scripts/postgres/apply-roles.sh
grep -Fx '\set bootstrap_roles false' "$SQL"
scripts/postgres/apply-roles.sh --bootstrap -- "$tmp/psql command" 'db name' '*'
grep -Fx '\set bootstrap_roles true' "$SQL"
echo "OK PostgreSQL role application preserves argument boundaries"
