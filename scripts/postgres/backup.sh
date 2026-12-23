#!/usr/bin/env bash
# Run from an off-host machine with kubectl access to TaskFlow and the backup
# age public key. See docs/DISASTER_RECOVERY.md.
set -euo pipefail

if [[ $# -ne 3 || -z ${1:-} || -z ${2:-} || -z ${3:-} ]]; then
  echo "Usage: $0 <kube-context> <backup-directory> <age-recipient>" >&2
  exit 2
fi

context=$1
destination=$(cd -- "$2" && pwd -P)
recipient=$3

umask 077
stamp=$(date -u +%Y%m%dT%H%M%SZ)
partial=$(mktemp "$destination/.taskflow-$stamp.XXXXXX")
trap 'rm -f -- "$partial"' EXIT

# No TTY: pg_dump writes binary data. pipefail prevents publishing an encrypted
# partial dump if the database or the exec connection fails.
kubectl --context="$context" -n taskflow exec deploy/postgres-db -c postgres -- \
  pg_dump --no-password --username=postgres --dbname=taskflow --format=custom |
  age --recipient "$recipient" > "$partial"

name=${partial##*/}
archive="$destination/${name#.}.dump.age"
# Publish atomically on the same filesystem without overwriting an earlier run.
ln "$partial" "$archive"
printf '%s\n' "$archive"
