output "kubeconfig_path" {
  value       = abspath(var.kubeconfig_path)
  description = "Absolute path to the downloaded kubeconfig file"
}

output "node_ip" {
  value       = local.node_ip
  description = "The node IP used to fetch the kubeconfig"
}
