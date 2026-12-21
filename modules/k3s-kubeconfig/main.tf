locals {
  # var.ip_address may be plain (192.168.1.50) or CIDR (192.168.1.50/24);
  # strip any CIDR suffix so it can be used for SSH purposes.
  node_ip = split("/", var.ip_address)[0]
}

# k3s itself is installed at boot time via cloud-init in the ../proxmox
# module. This module's only job is to wait for that install to finish and
# pull the generated kubeconfig back to the machine running OpenTofu.
resource "terraform_data" "fetch_kubeconfig" {
  # Any change replaces the resource, which re-runs the fetch below.
  triggers_replace = {
    ip_address      = local.node_ip
    ssh_user        = var.ssh_user
    kubeconfig_path = abspath(var.kubeconfig_path)
    vm_recreate_id  = var.vm_recreate_id
  }

  provisioner "local-exec" {
    # `set -o pipefail` below is not POSIX; the default /bin/sh (dash on Debian/Ubuntu)
    # may reject it.
    interpreter = ["bash", "-c"]
    # SECURITY NOTE: StrictHostKeyChecking is disabled and UserKnownHostsFile=/dev/null so
    # the first boot (unknown host key) doesn't hang. This is acceptable for a single-node
    # homelab but is MITM-exposed. For anything shared, pin the host key: capture it from
    # the VM's cloud-init (echo /etc/ssh/ssh_host_ed25519_key.pub) and use a known_hosts file.
    command = <<-EOT
      set -euo pipefail
      # BatchMode: never block on a prompt; ConnectTimeout: a dead host fails the attempt
      # instead of hanging on the TCP handshake.
      SSH_OPTS='-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o ConnectTimeout=10'
      SSH_TARGET='${var.ssh_user}@${local.node_ip}'

      # Bounded wait so a failed cloud-init/k3s install surfaces as an error instead of
      # an endless loop: 120 tries of up to 10s connect timeout + 5s sleep, i.e. 10
      # minutes when the VM answers SSH and up to 30 minutes while it does not.
      tries=0
      until ssh $SSH_OPTS "$SSH_TARGET" 'sudo test -f /etc/rancher/k3s/k3s.yaml'; do
        tries=$((tries + 1))
        if [ "$tries" -ge 120 ]; then
          echo "Timed out waiting for k3s on ${local.node_ip}; check 'cloud-init status --long' and /var/log/cloud-init-output.log on the node." >&2
          exit 1
        fi
        echo "Waiting for cloud-init to finish installing k3s on ${local.node_ip}... ($tries/120)"
        sleep 5
      done

      # The kubeconfig holds the cluster-admin client key: create it 0600 from the
      # start (umask) in a temp file next to the target, and move it into place only
      # once complete, so a failed SSH never leaves a truncated or world-readable file.
      umask 077
      dest='${abspath(var.kubeconfig_path)}'
      tmp="$(mktemp "$dest.XXXXXX")"
      trap 'rm -f "$tmp"' EXIT
      ssh $SSH_OPTS "$SSH_TARGET" 'sudo cat /etc/rancher/k3s/k3s.yaml' \
        | sed 's|127.0.0.1|${local.node_ip}|g' > "$tmp"
      [ -s "$tmp" ] || { echo "fetched kubeconfig is empty" >&2; exit 1; }
      chmod 600 "$tmp"
      mv -f "$tmp" "$dest"
      trap - EXIT
      echo "Kubeconfig fetched successfully: ${abspath(var.kubeconfig_path)}"
    EOT
  }
}

# Built-in replacement for hashicorp/null (no provider to download). The move is a
# pure rename in state: the plan shows "has moved", 0 to change, and the fetch does
# not run again.
moved {
  from = null_resource.fetch_kubeconfig
  to   = terraform_data.fetch_kubeconfig
}
