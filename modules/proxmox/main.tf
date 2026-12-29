# Ubuntu 26.04 (Resolute) Cloud Image, pinned to the 2026-11-08 release image.
# The checksum comes from that release's SHA256SUMS, whose signature verifies
# against the Ubuntu cloud image signing key (ubuntu-cloudimage-keyring).
resource "proxmox_download_file" "ubuntu_cloud_image" {
  content_type        = "iso"
  datastore_id        = "local"
  node_name           = var.proxmox_node
  url                 = "https://cloud-images.ubuntu.com/releases/resolute/release-20261108/ubuntu-26.04-server-cloudimg-amd64.img"
  checksum            = "7b90593f5532b49b7e3fe3d2743f0d1f0d822e5b07cebcd8e00c0df8069ecab9"
  checksum_algorithm  = "sha256"
  file_name           = "ubuntu-26.04-server-cloudimg-amd64.img"
  overwrite           = false
  overwrite_unmanaged = true
}

resource "proxmox_virtual_environment_file" "cloud_config" {
  content_type = "snippets"
  datastore_id = "local"
  node_name    = var.proxmox_node

  source_raw {
    # Rendered from templates/cloud-init.yaml.tftpl (runbook comments live there).
    data = templatefile("${path.module}/templates/cloud-init.yaml.tftpl", {
      ssh_user          = var.ssh_user
      ssh_public_key    = var.ssh_public_key
      k3s_token         = var.k3s_token
      k3s_version       = var.k3s_version
      ip_address        = var.ip_address
      proxmox_node      = var.proxmox_node
      docker_hub_mirror = var.docker_hub_mirror
    })
    file_name = "k3s-cloud-config.yaml"
  }
}

resource "proxmox_virtual_environment_vm" "k3s_node" {
  name      = var.vm_name
  node_name = var.proxmox_node
  vm_id     = var.vm_id

  agent {
    enabled = true
    trim    = true
    # Nothing reads the agent's IP addresses (the address is static, see the
    # k3s_node_ip output), but by default create and refresh waited up to 15m for
    # the agent to report one. On first boot the agent only starts after
    # package_upgrade, and a stopped VM made every plan wait out the timeout.
    wait_for_ip {
      disabled = true
    }
  }

  description     = "K3s Single Node Cluster managed by OpenTofu"
  tags            = ["kubernetes", "k3s"]
  stop_on_destroy = true
  on_boot         = true

  # This VM is the whole cluster, so an apply must never power it off on its own.
  # The provider default (true) shuts the VM down and starts it again whenever a
  # change is not hot-pluggable (cpu_cores, memory_size in either direction, rng,
  # agent, scsi_hardware, ip_config), and the plan shows only an in-place update.
  # With false the change is stored as pending and the apply ends with a warning;
  # it takes effect at the next Proxmox-side stop/start (`qm reboot <vm_id>` on the
  # host; a reboot from inside the guest does not apply pending changes). The
  # provider reads the configuration with pending changes applied, so later plans
  # are clean: `qm pending <vm_id>` shows what still waits for the restart.
  # A disk_size increase is applied online, but fails if it is combined with such
  # a change in one apply: resize the disk in its own apply.
  reboot_after_update = false

  scsi_hardware = "virtio-scsi-single"

  rng {
    source = "/dev/urandom"
  }

  cpu {
    cores = var.cpu_cores
    type  = "host"
  }

  memory {
    dedicated = var.memory_size
    floating  = var.memory_size
  }

  disk {
    datastore_id = var.datastore_id
    file_id      = proxmox_download_file.ubuntu_cloud_image.id
    interface    = "scsi0"
    size         = var.disk_size
    iothread     = true
    ssd          = true
    discard      = "on"
  }

  initialization {
    # Explicit instead of the provider default (local-lvm), so a host without
    # local-lvm can place the cloud-init drive; the default keeps today's value.
    datastore_id = var.cloudinit_datastore_id

    ip_config {
      ipv4 {
        address = var.ip_address
        gateway = trimspace(var.gateway)
      }
    }

    user_data_file_id = proxmox_virtual_environment_file.cloud_config.id
  }

  network_device {
    bridge = var.network_bridge
    # One virtio-net queue pair per vCPU spreads RX/TX softirq work across all
    # cores. Proxmox applies a change on a running VM as a NIC hot-replug.
    queues = var.cpu_cores
  }

  operating_system {
    type = "l26"
  }

  lifecycle {
    # This VM is the whole cluster: its root disk holds the k3s datastore (kine
    # state.db) and nothing backs it up yet (REL-02 in docs/BACKLOG.md). Any
    # plan that would destroy or replace it now fails instead of relying on someone
    # reading the plan. To rebuild or retire the node on purpose, remove this line,
    # apply, and restore it afterwards.
    prevent_destroy = true

    # user_data_file_id is ForceNew: never replace the node because the cloud-init
    # snippet changed. Snippet edits apply to new nodes; the running node is changed
    # by hand (docs/reports/REMEDIATION_PLAN_2026-10.md REL-00).
    # disk[0].file_id is ForceNew too: the root disk is a one-time copy of the cloud
    # image, so re-pinning or re-downloading the image must not rebuild the node
    # (the release-20260927 pin replaced the download and planned a VM replacement).
    ignore_changes = [tags, initialization[0].user_account, network_device[0].mac_address, initialization[0].user_data_file_id, disk[0].file_id]
  }
}
