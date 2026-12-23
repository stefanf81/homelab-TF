#!/usr/bin/env bash
# scripts/postgres/restore.sh must stop at the first failure: a partial dump never
# reaches pg_restore, and a failed restore never enables the runtime roles. The tools
# are stubs; no database, keys or network.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin" "$tmp/scratch dir" "$tmp/postgres"
cp scripts/postgres/restore.sh "$tmp/postgres/"

stub() { # <path> <status> [output]
  printf '#!/bin/sh\necho %s >> "$CALLS"\nprintf %%s "%s"\nexit %s\n' "${1##*/}" "${3:-}" "$2" > "$1"
  chmod +x "$1"
}

check() { # <name> <age status> <pg_restore status> <expected calls>
  local status=0 calls
  : > "$tmp/calls"
  stub "$tmp/bin/age" "$2" "dump"
  stub "$tmp/bin/pg_restore" "$3"
  stub "$tmp/postgres/apply-roles.sh" 0
  # As the left operand of ||, where Bash ignores `set -e` in a subshell: the caller's
  # context must not matter.
  CALLS="$tmp/calls" PATH="$tmp/bin:$PATH" PGHOST=stub \
    "$tmp/postgres/restore.sh" archive identity "$tmp/scratch dir" > "$tmp/out" 2>&1 || status=$?
  calls=$(paste -sd ' ' "$tmp/calls")
  if [[ $calls != "$4" || $((status == 0)) -ne $(($2 == 0 && $3 == 0)) ]]; then
    echo "FAIL $1: exit $status, called: $calls (want: $4)" >&2
    cat "$tmp/out" >&2
    exit 1
  fi
  if [[ -n $(ls -A "$tmp/scratch dir") ]]; then
    echo "FAIL $1: the decrypted dump was left behind" >&2
    exit 1
  fi
  echo "  OK $1"
}

check "failed decryption with partial output stops before pg_restore" 1 0 "age"
check "failed pg_restore stops before the roles" 0 1 "age pg_restore"
check "successful restore applies the roles" 0 0 "age pg_restore apply-roles.sh"
