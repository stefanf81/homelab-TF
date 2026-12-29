#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 3 ]]; then
  echo "Usage: $0 NODE_IP SSH_USER DESTINATION" >&2
  exit 2
fi

node_ip=$1
ssh_user=$2
dest=$3
if [[ ! $node_ip =~ ^([0-9]+(\.[0-9]+){3}|[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*)$ ||
      ! $ssh_user =~ ^[a-z_][a-z0-9_-]{0,31}$ || -z $dest ]]; then
  echo "Expected a node IP address, a Linux SSH user and a kubeconfig destination" >&2
  exit 2
fi
[[ $dest = /* ]] || dest="$PWD/$dest"
if [[ -d $dest ]]; then
  echo "Kubeconfig destination is a directory: $dest" >&2
  exit 2
fi

# Accept the unknown host key on first boot, as before. Pin host keys for use
# outside this single-node homelab. Keep connection and readiness retries bounded.
ssh_opts=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes
          -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=2)
ssh_target="$ssh_user@$node_ip"
tries=0
until ssh "${ssh_opts[@]}" -- "$ssh_target" 'sudo -n test -f /etc/rancher/k3s/k3s.yaml'; do
  tries=$((tries + 1))
  if [[ $tries -ge 120 ]]; then
    echo "Timed out waiting for k3s on $node_ip; check 'cloud-init status --long' on the node." >&2
    exit 1
  fi
  echo "Waiting for cloud-init to finish installing k3s on $node_ip... ($tries/120)"
  sleep 5
done

api_host=$node_ip
[[ $api_host != *:* ]] || api_host="[$api_host]"
umask 077
tmp=$(mktemp "$dest.XXXXXX")
trap 'rm -f "$tmp"' EXIT
ssh "${ssh_opts[@]}" -- "$ssh_target" 'sudo -n cat /etc/rancher/k3s/k3s.yaml' |
  awk -v host="$api_host" '
    /^[[:space:]]*server:[[:space:]]+https:\/\/(127\.0\.0\.1|\[::1\]):/ {
      sub(/https:\/\/(127\.0\.0\.1|\[::1\]):/, "https://" host ":")
      found = 1
    }
    { print }
    END { if (!found) { print "Missing loopback server URL in fetched kubeconfig" > "/dev/stderr"; exit 1 } }
  ' > "$tmp"
mv -f "$tmp" "$dest"
printf 'Kubeconfig fetched successfully: %s\n' "$dest"
