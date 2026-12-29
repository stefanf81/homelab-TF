#!/usr/bin/env bash
# Stub state and SSH: exercise make kubeconfig with no VM or provider access.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/tofu" <<'STUB'
#!/usr/bin/env bash
[[ $1 == -chdir=. && $2 == output && $3 == -raw ]] || exit 99
case "$4" in
  node_ip) printf '%s' '2001:db8::55' ;;
  kubeconfig_ssh_user) printf '%s' 'deploy' ;;
  kubeconfig_path) printf '%s' "$DEST" ;;
  *) exit 99 ;;
esac
STUB
cat > "$tmp/ssh" <<'STUB'
#!/usr/bin/env bash
set -eu
while [[ $1 == -o ]]; do shift 2; done
[[ $# == 3 && $1 == -- && $2 == deploy@2001:db8::55 ]]
case "$3" in
  'sudo -n test -f /etc/rancher/k3s/k3s.yaml') exit 0 ;;
  'sudo -n cat /etc/rancher/k3s/k3s.yaml')
    printf 'clusters:\n- cluster:\n    server: https://127.0.0.1:6443\n  name: 127.0.0.1\n'
    exit "${SSH_FETCH_STATUS:-0}"
    ;;
  *) exit 99 ;;
esac
STUB
chmod +x "$tmp/tofu" "$tmp/ssh"
export PATH="$tmp:$PATH"
export DEST="$tmp/kubeconfig 'with spaces' \$(literal).yaml"
unset K3S_NODE_IP K3S_SSH_USER K3S_KUBECONFIG_PATH
make kubeconfig
grep -Fx '    server: https://[2001:db8::55]:6443' "$DEST"
grep -Fx '  name: 127.0.0.1' "$DEST"
[[ $(find "$DEST" -perm 0600 -print) == "$DEST" ]]
cp "$DEST" "$tmp/expected"
if SSH_FETCH_STATUS=1 make kubeconfig; then
  echo "Partial SSH fetch was accepted" >&2
  exit 1
fi
cmp "$DEST" "$tmp/expected"
[[ $(find "$tmp" -name 'kubeconfig*.yaml.*' -print) == "" ]]
echo "OK kubeconfig refresh reads state only and replaces the file atomically"
