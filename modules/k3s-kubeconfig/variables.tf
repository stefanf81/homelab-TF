variable "ip_address" {
  type        = string
  description = "Node address, plain or with a CIDR suffix (the suffix is stripped)"
}

variable "ssh_user" {
  type        = string
  description = "The user to SSH in as (created by cloud-init in the proxmox module)"
  default     = "ubuntu"
}

variable "kubeconfig_path" {
  type        = string
  description = "Where to write the fetched kubeconfig"
  default     = "./kubeconfig.yaml"
}

variable "vm_recreate_id" {
  type        = string
  description = "Changes whenever the VM is recreated (proxmox module output k3s_node_build_id); a change re-fetches the kubeconfig"
}
