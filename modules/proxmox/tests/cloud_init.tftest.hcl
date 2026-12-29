# Renders the cloud-init snippet (templates/cloud-init.yaml.tftpl) against a mocked
# Proxmox provider and checks the values that matter on a new node. The plan is
# targeted at the snippet: the VM's computed NIC block cannot be mocked.
# Run with `make test` (or `tofu -chdir=modules/proxmox test`).
mock_provider "proxmox" {
  # The VM validates file IDs (datastore:content/name); random mock IDs fail that.
  mock_resource "proxmox_download_file" {
    defaults = {
      id = "local:iso/ubuntu-26.04-server-cloudimg-amd64.img"
    }
  }
  mock_resource "proxmox_virtual_environment_file" {
    defaults = {
      id = "local:snippets/k3s-cloud-config.yaml"
    }
  }
}

variables {
  proxmox_node      = "homelab"
  datastore_id      = "local-lvm"
  network_bridge    = "vmbr0"
  ssh_public_key    = " ssh-ed25519 AAAAtest ops: # provisioner\n"
  ip_address        = "192.0.2.55/24"
  gateway           = "192.0.2.1"
  k3s_token         = "tok\"en"
  k3s_version       = "v1.37.4+k3s1"
  docker_hub_mirror = ""
}

run "renders_k3s_config" {
  command = plan

  plan_options {
    target = [proxmox_virtual_environment_file.cloud_config]
  }

  assert {
    condition     = strcontains(proxmox_virtual_environment_file.cloud_config.source_raw[0].data, "INSTALL_K3S_VERSION=\"v1.37.4+k3s1\" sh /tmp/k3s-install.sh server")
    error_message = "the installer must pin k3s_version"
  }

  assert {
    # jsonencode keeps a token with quotes valid YAML.
    condition     = strcontains(proxmox_virtual_environment_file.cloud_config.source_raw[0].data, "token: \"tok\\\"en\"")
    error_message = "the k3s token must be JSON-escaped in config.yaml"
  }

  assert {
    condition     = strcontains(proxmox_virtual_environment_file.cloud_config.source_raw[0].data, "- \"192.0.2.55\"")
    error_message = "tls-san must be the node address without its prefix length"
  }

  assert {
    condition     = startswith(proxmox_virtual_environment_file.cloud_config.source_raw[0].data, "#cloud-config\n")
    error_message = "cloud-init only reads user data that starts with #cloud-config"
  }

  assert {
    condition     = can(yamldecode(proxmox_virtual_environment_file.cloud_config.source_raw[0].data))
    error_message = "the rendered snippet must be valid YAML"
  }

  assert {
    condition     = yamldecode(proxmox_virtual_environment_file.cloud_config.source_raw[0].data).users[1].ssh_authorized_keys[0] == trimspace(var.ssh_public_key)
    error_message = "the full SSH key comment must survive YAML rendering as a string"
  }

  assert {
    condition     = !strcontains(proxmox_virtual_environment_file.cloud_config.source_raw[0].data, "MIRROR_EOF")
    error_message = "an empty mirror must omit the registry setup command"
  }
}

run "docker_hub_mirror" {
  command = plan

  plan_options {
    target = [proxmox_virtual_environment_file.cloud_config]
  }

  variables {
    docker_hub_mirror = " https://mirror.gcr.io:5000/cache "
  }

  assert {
    condition     = strcontains(proxmox_virtual_environment_file.cloud_config.source_raw[0].data, "- \"https://mirror.gcr.io:5000/cache\"")
    error_message = "the mirror must be written to registries.yaml"
  }

  assert {
    condition     = can(yamldecode(proxmox_virtual_environment_file.cloud_config.source_raw[0].data))
    error_message = "the snippet must still be valid YAML with the mirror enabled"
  }
}
