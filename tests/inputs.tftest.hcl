# Root input validation, planned against a mocked Proxmox provider: no credentials,
# no network, nothing is created. Run with `make test` (or `tofu test`).
mock_provider "proxmox" {}

# The proxmox module has its own tests (modules/proxmox/tests); here only its
# outputs feed the kubeconfig module.
override_module {
  target = module.proxmox
  outputs = {
    k3s_node_ip       = "192.0.2.55"
    k3s_node_build_id = "900-BC:24:11:00:00:01"
    k3s_node_id       = "900"
  }
}

variables {
  proxmox_endpoint  = "https://192.0.2.10:8006/"
  proxmox_api_token = "root@pam!test=00000000-0000-0000-0000-000000000000"
  proxmox_node      = "homelab"
  ssh_public_key    = "ssh-ed25519 AAAAtest"
  ip_address        = "192.0.2.55/24"
  gateway           = "192.0.2.1"
  k3s_token         = "test-token"
}

run "valid_inputs_plan" {
  command = plan

  assert {
    condition     = output.kubeconfig_path == abspath("./kubeconfig.yaml")
    error_message = "kubeconfig_path must default to ./kubeconfig.yaml, made absolute"
  }
}

run "ip_address_needs_prefix_length" {
  command = plan

  variables {
    ip_address = "192.0.2.55"
  }

  expect_failures = [var.ip_address]
}

run "k3s_version_format" {
  command = plan

  variables {
    k3s_version = "1.37.3"
  }

  expect_failures = [var.k3s_version]
}

run "ssh_user_cannot_be_an_option" {
  command = plan
  variables {
    ssh_user = "-oProxyCommand"
  }
  expect_failures = [var.ssh_user]
}

run "ssh_public_key_must_be_one_line" {
  command = plan
  variables {
    ssh_public_key = "ssh-ed25519 AAAAtest\nextra"
  }
  expect_failures = [var.ssh_public_key]
}

run "gateway_must_be_an_ip" {
  command = plan
  variables {
    gateway = "192.0.2.999"
  }
  expect_failures = [var.gateway]
}

run "mirror_must_be_http_or_https" {
  command = plan
  variables {
    docker_hub_mirror = "file:///etc/registry"
  }
  expect_failures = [var.docker_hub_mirror]
}
