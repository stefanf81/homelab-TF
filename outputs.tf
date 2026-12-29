output "node_ip" {
  value       = module.proxmox.k3s_node_ip
  description = "Address of the k3s node (keep equal to NODE_IP in gitops/clusters/taskflow/cluster-vars.yaml)"
}

output "vm_id" {
  value       = module.proxmox.k3s_node_id
  description = "Proxmox ID of the k3s VM"
}

output "kubeconfig_path" {
  value       = module.k3s_kubeconfig.kubeconfig_path
  description = "Absolute path of the fetched kubeconfig: export KUBECONFIG=$(tofu output -raw kubeconfig_path)"
}

output "kubeconfig_ssh_user" {
  value       = trimspace(var.ssh_user)
  description = "SSH login used by make kubeconfig to fetch from an existing node"
}
