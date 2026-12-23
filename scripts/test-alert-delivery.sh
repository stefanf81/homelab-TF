#!/usr/bin/env bash
# Send one synthetic alert to a local Alertmanager port-forward or test server.
set -euo pipefail

port=${1:-9093}
if [[ $# -gt 1 || ! $port =~ ^[0-9]{1,5}$ ]] || ((10#$port < 1 || 10#$port > 65535)); then
  echo "Usage: $0 [local-alertmanager-port]" >&2
  exit 2
fi

# Use an independent alert group for each run, so deduplication doesn't hide
# subsequent tests. Send both timestamps explicitly (UTC on macOS and Linux).
alert="DeliveryTest_$(date -u +%Y%m%dT%H%M%SZ)_$$"
python3 - "$alert" <<'PY' | curl --silent --show-error --fail-with-body --max-time 10 \
  --noproxy 127.0.0.1 --header 'Content-Type: application/json' \
  --data-binary @- "http://127.0.0.1:$port/api/v2/alerts"
import datetime
import json
import sys

now = datetime.datetime.now(datetime.timezone.utc)
print(json.dumps([{
    "labels": {"alertname": sys.argv[1], "namespace": "monitoring", "severity": "critical"},
    "annotations": {"summary": "Synthetic TaskFlow alert delivery test"},
    "startsAt": now.isoformat(timespec="seconds"),
    "endsAt": (now + datetime.timedelta(minutes=5)).isoformat(timespec="seconds"),
}]))
PY
printf 'Alertmanager accepted %s. Confirm that ID at the configured receiver.\n' "$alert"
