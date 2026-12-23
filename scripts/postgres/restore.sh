#!/usr/bin/env bash
# Restore an encrypted archive from backup.sh into an empty taskflow database, then
# apply and verify the runtime roles. See docs/DISASTER_RECOVERY.md.
#
# Run apply-roles.sh --bootstrap on the target first. Needs age, pg_restore and psql
# of the target's major version, and what apply-roles.sh needs (sops, ruby).
set -euo pipefail

if [[ $# -ne 3 || -z ${1:-} || -z ${2:-} || -z ${3:-} ]]; then
  echo "Usage: PGHOST=<host> [PGPORT=<port>] $0 <archive.dump.age> <age-identity-file> <scratch-directory>" >&2
  exit 2
fi
# No default: an unset PGHOST would restore into whatever server runs locally.
if [[ -z ${PGHOST:-} ]]; then
  echo "PGHOST must name the server to restore into" >&2
  exit 2
fi

archive=$1
identity=$2
scripts=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

umask 077
work=$(mktemp -d "$3/taskflow-restore.XXXXXX")
trap 'rm -rf -- "$work"' EXIT

# age writes each chunk as soon as it has authenticated it, so a truncated or damaged
# archive leaves a partial dump behind. Only its exit status says the dump is whole.
if ! age --decrypt -i "$identity" "$archive" > "$work/taskflow.dump"; then
  echo "Decryption failed; the database was not touched." >&2
  exit 1
fi
if ! pg_restore --exit-on-error --single-transaction --username=postgres --dbname=taskflow "$work/taskflow.dump"; then
  echo "pg_restore failed and rolled back; the runtime roles were not applied." >&2
  exit 1
fi

cd -- "$scripts"
PSQL='psql -X -U postgres -d taskflow' ./apply-roles.sh
