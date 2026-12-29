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
    ssh_user        = trimspace(var.ssh_user)
    kubeconfig_path = abspath(var.kubeconfig_path)
    vm_recreate_id  = var.vm_recreate_id
  }

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = "bash \"$FETCH_SCRIPT\" \"$NODE_IP\" \"$SSH_USER\" \"$KUBECONFIG_DEST\""
    environment = {
      FETCH_SCRIPT    = abspath("${path.module}/fetch.sh")
      NODE_IP         = local.node_ip
      SSH_USER        = trimspace(var.ssh_user)
      KUBECONFIG_DEST = abspath(var.kubeconfig_path)
    }
  }
}

# Built-in replacement for hashicorp/null (no provider to download). The move is a
# pure rename in state: the plan shows "has moved", 0 to change, and the fetch does
# not run again.
moved {
  from = null_resource.fetch_kubeconfig
  to   = terraform_data.fetch_kubeconfig
}
