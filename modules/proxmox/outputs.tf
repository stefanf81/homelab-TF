output "k3s_node_ip" {
  # The address is assigned statically through cloud-init, so take it from the input.
  # Indexing the guest agent's interface list (ipv4_addresses[1][0]) fails plan/destroy
  # with "Invalid index" whenever the agent is not reporting (VM stopped or still booting)
  # and silently depends on the NIC being the second interface.
  value       = split("/", var.ip_address)[0]
  description = "The IP address of the deployed VM"
}

output "k3s_node_build_id" {
  # Changes whenever the VM is recreated: Proxmox assigns a new MAC address to the
  # NIC of a new VM, while vm_id (k3s_node_id) stays the same. The kubeconfig
  # module re-fetches on a change of this value (new cluster CA and certs).
  value       = "${proxmox_virtual_environment_vm.k3s_node.id}-${proxmox_virtual_environment_vm.k3s_node.network_device[0].mac_address}"
  description = "An identifier that changes when the VM is rebuilt"
}

output "k3s_node_id" {
  value       = proxmox_virtual_environment_vm.k3s_node.id
  description = "The unique Proxmox ID of the virtual machine"
}
