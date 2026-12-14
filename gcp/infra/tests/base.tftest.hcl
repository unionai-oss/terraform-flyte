# The shared base (main.tf): labels, zones, the cluster's security inputs, Cloud NAT, the node pools, and what the spot
# settings do to them. The same file in terraform-flyte and terraform-union-dataplane: the variables a root does not
# declare are ignored by terraform test.
#
# terraform test cannot read the inputs of a module, and module.gke is overridden anyway (its endpoint_dns output
# indexes a block that mock providers leave empty). So what reaches the modules is checked in two steps: the locals
# main.tf builds the inputs from are asserted here, and main.tf's text is asserted to pass exactly those locals,
# anchored to whole lines so a commented-out argument does not count.

mock_provider "google" {
  mock_data "google_compute_zones" {
    defaults = { names = ["zone-a", "zone-b", "zone-c", "zone-d"] }
  }
}
mock_provider "google-beta" {}
mock_provider "random" {}

override_resource {
  target          = random_id.suffix
  override_during = plan
  values          = { hex = "abcd1234" }
}

override_module {
  target = module.gke
  outputs = {
    ca_certificate     = "Y2E="
    endpoint           = "192.0.2.1"
    identity_namespace = "test-project.svc.id.goog"
    name               = "test-base"
    service_account    = "node@test-project.iam.gserviceaccount.com"
  }
}

# Only the base's inputs and the pools that differ between the repositories' defaults; the rest are the product's
# required inputs, which the other repository does not declare.
variables {
  name                       = "test-base"
  project_id                 = "test-project"
  region                     = "test-region"
  labels                     = { team = "data" }
  master_authorized_networks = [{ cidr_block = "203.0.113.0/24", display_name = "office" }]
  worker_node_pool           = { enabled = false }
  buildkit_node_pool         = { enabled = false }

  exposure         = "tailscale"
  enable_tailscale = true
  tailscale        = { tailnet = "tail1234", oauth_client_id = "client-id" }
}

# Every check on these inputs shares one plan: each run block re-plans the whole root against the mocks.
run "base_with_default_inputs" {
  command = plan

  assert {
    condition     = local.labels == { "managed-by" = "terraform", "stack" = "test-base", "team" = "data" }
    error_message = "labels must merge managed-by and stack with var.labels"
  }

  assert {
    condition     = jsonencode(local.zones) == jsonencode(["zone-a", "zone-b", "zone-c"])
    error_message = "without zones the cluster uses the first three zones that are UP"
  }

  assert {
    condition     = local.regional
    error_message = "the cluster is regional by default"
  }

  assert {
    condition     = local.node_pools[0].disk_size_gb == 100
    error_message = "the system pool's boot disk is the module's default 100 GB unless set"
  }

  # The Kubernetes API is never open to any address by default (CONVENTIONS.md section 2): the authorized networks
  # reach the module (the next two runs: an empty list is rejected, and allow_public_api_endpoint is what accepts
  # one), and the nodes are private.
  assert {
    condition = (
      local.cluster_security.enable_private_nodes &&
      !local.cluster_security.enable_private_endpoint &&
      local.cluster_security.master_authorized_networks == var.master_authorized_networks &&
      local.cluster_security.identity_namespace == "enabled"
    )
    error_message = "private nodes, the authorized networks and Workload Identity must be set from the cluster_security local"
  }

  # Dataplane V2 by default, and then not the Calico addon, which GKE rejects next to it.
  assert {
    condition = (
      local.cluster_security.datapath_provider == "ADVANCED_DATAPATH" &&
      !local.cluster_security.network_policy
    )
    error_message = "by default the cluster uses Dataplane V2 (ADVANCED_DATAPATH) with the Calico addon off"
  }

  # Node auto-provisioning is off whatever the profile is.
  assert {
    condition     = local.cluster_autoscaling.autoscaling_profile == "BALANCED" && !local.cluster_autoscaling.enabled
    error_message = "the autoscaling profile is BALANCED by default and node auto-provisioning is off"
  }

  assert {
    condition = alltrue([for line in [
      "  datapath_provider = local.cluster_security.datapath_provider",
      "  network_policy    = local.cluster_security.network_policy",
      "  cluster_autoscaling = local.cluster_autoscaling",
      "  node_pools_labels        = local.node_pools_labels",
      "  node_pools_taints        = local.node_pools_taints",
    ] : can(regex("(?m)^${line}$", one(regexall("(?s)\nmodule \"gke\" \\{\n.*?\n\\}\n", file("${path.module}/main.tf")))))])
    error_message = "module.gke must take the datapath, network policy and autoscaling inputs from the locals, and the sandbox pool's labels and taints"
  }

  # GKE Sandbox's node pool setting is only in the beta variant of the module.
  assert {
    condition     = can(regex("(?m)^  source  = \"terraform-google-modules/kubernetes-engine/google//modules/beta-private-cluster\"$", file("${path.module}/main.tf")))
    error_message = "module.gke must be the beta-private-cluster variant, which has sandbox_enabled"
  }

  # Both sandbox pools are off by default.
  assert {
    condition     = !contains([for p in local.node_pools : p.name], "gvisor-pool") && !contains([for p in local.node_pools : p.name], "microvm-pool")
    error_message = "the sandbox pools are off by default"
  }

  assert {
    condition     = jsonencode(local.node_pools_taints) == "{}" && jsonencode(local.node_pools_labels) == "{}"
    error_message = "without the microVM pool there is no taint or label to pass"
  }

  assert {
    condition = alltrue([for line in [
      "  enable_private_nodes       = local.cluster_security.enable_private_nodes",
      "  enable_private_endpoint    = local.cluster_security.enable_private_endpoint",
      "  master_authorized_networks = local.cluster_security.master_authorized_networks",
      "  identity_namespace = local.cluster_security.identity_namespace",
      "  regional          = local.regional",
      "  zones             = local.zones",
      "  node_pools               = local.node_pools",
      "  remove_default_node_pool = true",
    ] : can(regex("(?m)^${line}$", one(regexall("(?s)\nmodule \"gke\" \\{\n.*?\n\\}\n", file("${path.module}/main.tf")))))])
    error_message = "module.gke must take its security inputs from local.cluster_security, its pools from local.node_pools, and drop the default pool"
  }

  # On a private cluster the control plane reaches nodes only on 443 and 10250; the pod webhook listens on 9443.
  assert {
    condition = alltrue([for line in [
      "  add_master_webhook_firewall_rules = true",
      "  firewall_inbound_ports            = \\[\"8443\", \"9443\"\\]",
    ] : can(regex("(?m)^${line}$", one(regexall("(?s)\nmodule \"gke\" \\{\n.*?\n\\}\n", file("${path.module}/main.tf")))))])
    error_message = "module.gke must open the webhook ports (9443 among them) from the control plane to the nodes"
  }

  assert {
    condition = alltrue([for line in [
      "    enable_dynamic_port_allocation      = local.nat.enable_dynamic_port_allocation",
      "    enable_endpoint_independent_mapping = local.nat.enable_endpoint_independent_mapping",
      "    min_ports_per_vm                    = local.nat.min_ports_per_vm",
    ] : can(regex("(?m)^${line}$", one(regexall("(?s)\nmodule \"router\" \\{\n.*?\n\\}\n", file("${path.module}/main.tf")))))])
    error_message = "module.router must take its Cloud NAT port settings from local.nat"
  }

  assert {
    condition     = local.nat.enable_dynamic_port_allocation && !local.nat.enable_endpoint_independent_mapping
    error_message = "Cloud NAT uses dynamic port allocation, which requires endpoint-independent mapping to be off"
  }

  assert {
    condition     = [for p in local.node_pools : p.name] == ["system"]
    error_message = "with the optional pools off the system pool is the only one"
  }

  # On-demand by default, and then no kubelet settings at all: the shutdown keys are only valid on Spot nodes.
  assert {
    condition = (
      !local.node_pools[0].spot &&
      !contains(keys(local.node_pools[0]), "shutdown_grace_period_seconds") &&
      !contains(keys(local.node_pools[0]), "shutdown_grace_period_critical_pods_seconds") &&
      !contains(keys(local.node_pools[0]), "cpu_manager_policy")
    )
    error_message = "the system pool is on-demand by default and gets no kubelet settings"
  }
}

run "api_endpoint_needs_authorized_networks" {
  command = plan

  variables {
    master_authorized_networks = []
  }

  expect_failures = [var.master_authorized_networks]
}

run "open_api_endpoint_needs_explicit_opt_in" {
  command = plan

  variables {
    master_authorized_networks = []
    allow_public_api_endpoint  = true
  }

  assert {
    condition     = length(local.cluster_security.master_authorized_networks) == 0
    error_message = "an empty list is accepted only with allow_public_api_endpoint = true"
  }
}

run "system_pool_on_spot_reaches_the_node_pool" {
  command = plan

  variables {
    system_node_pool = { spot = true }
    worker_node_pool = { enabled = true, spot = true }
  }

  assert {
    condition     = local.node_pools[0].name == "system" && local.node_pools[0].spot
    error_message = "system_node_pool.spot must reach the system pool passed to the module"
  }

  # The module copies node_pools[0]'s kubelet settings, without its spot flag, into the default pool it creates with
  # the cluster, and GKE rejects shutdown settings there (a live apply failed on it: main.tf, system_pool). So the
  # first pool must never carry them, Spot or not.
  assert {
    condition = (
      !contains(keys(local.node_pools[0]), "shutdown_grace_period_seconds") &&
      !contains(keys(local.node_pools[0]), "shutdown_grace_period_critical_pods_seconds") &&
      !contains(keys(local.node_pools[0]), "cpu_manager_policy")
    )
    error_message = "the system pool (node_pools[0]) must get no kubelet shutdown settings, even on Spot"
  }

  assert {
    condition = (
      local.node_pools[1].name == "worker" &&
      local.node_pools[1].shutdown_grace_period_seconds == 120 &&
      local.node_pools[1].shutdown_grace_period_critical_pods_seconds == 15
    )
    error_message = "a spot worker pool gets 120 seconds of graceful shutdown, 15 of them for critical pods, by default"
  }

  # The module's kubelet_config block defaults cpu_manager_policy to "static", which would pin CPUs on every node of
  # the pool; GKE's own default, and what the pool had before, is "none".
  assert {
    condition     = local.node_pools[1].cpu_manager_policy == "none"
    error_message = "cpu_manager_policy must be \"none\" explicitly: the module would otherwise default it to \"static\""
  }
}

run "every_pool_on_spot" {
  command = plan

  variables {
    system_node_pool   = { spot = true }
    worker_node_pool   = { enabled = true, spot = true }
    gpu_node_pool      = { enabled = true, spot = true }
    buildkit_node_pool = { enabled = false }
  }

  assert {
    condition     = [for p in local.node_pools : p.name] == ["system", "worker", "gpu"]
    error_message = "system, worker and gpu pools"
  }

  assert {
    condition = alltrue([for p in slice(local.node_pools, 1, length(local.node_pools)) : (
      p.spot &&
      p.shutdown_grace_period_seconds == 120 &&
      p.shutdown_grace_period_critical_pods_seconds == 15 &&
      p.cpu_manager_policy == "none"
    )])
    error_message = "every spot pool after the system pool gets the graceful shutdown settings and cpu_manager_policy none"
  }

  assert {
    condition     = local.node_pools[0].spot && !contains(keys(local.node_pools[0]), "shutdown_grace_period_seconds")
    error_message = "the spot system pool gets none (main.tf, system_pool)"
  }
}

run "non_spot_pools_get_no_shutdown_settings" {
  command = plan

  variables {
    system_node_pool = { spot = true }
    worker_node_pool = { enabled = true }
    gpu_node_pool    = { enabled = true }
  }

  assert {
    condition = alltrue([for p in slice(local.node_pools, 1, 3) : (
      !p.spot &&
      !contains(keys(p), "shutdown_grace_period_seconds") &&
      !contains(keys(p), "shutdown_grace_period_critical_pods_seconds") &&
      !contains(keys(p), "cpu_manager_policy")
    )])
    error_message = "pools that are not spot get no graceful shutdown settings, and no kubelet_config block follows"
  }

  assert {
    condition     = local.node_pools[0].spot && !contains(keys(local.node_pools[0]), "shutdown_grace_period_seconds")
    error_message = "the spot system pool gets none either (main.tf, system_pool)"
  }
}

run "shutdown_grace_period_is_configurable" {
  command = plan

  variables {
    worker_node_pool           = { enabled = true, spot = true }
    spot_shutdown_grace_period = { total_seconds = 30, critical_pods_seconds = 0 }
  }

  assert {
    condition = (
      local.node_pools[1].shutdown_grace_period_seconds == 30 &&
      local.node_pools[1].shutdown_grace_period_critical_pods_seconds == 0
    )
    error_message = "the configured values reach the pool"
  }
}

run "shutdown_grace_period_null_leaves_it_unset" {
  command = plan

  variables {
    system_node_pool           = { spot = true }
    spot_shutdown_grace_period = null
    kubernetes_version         = "1.34"
  }

  assert {
    condition = (
      local.node_pools[0].spot &&
      !contains(keys(local.node_pools[0]), "shutdown_grace_period_seconds") &&
      !contains(keys(local.node_pools[0]), "cpu_manager_policy")
    )
    error_message = "null sets no kubelet settings, so a control plane older than 1.35 is accepted"
  }
}

run "rejects_total_that_gke_does_not_accept" {
  command = plan

  variables {
    spot_shutdown_grace_period = { total_seconds = 60 }
  }

  expect_failures = [var.spot_shutdown_grace_period]
}

run "rejects_zero_total" {
  command = plan

  variables {
    spot_shutdown_grace_period = { total_seconds = 0, critical_pods_seconds = 0 }
  }

  expect_failures = [var.spot_shutdown_grace_period]
}

run "rejects_critical_pods_not_below_total" {
  command = plan

  variables {
    spot_shutdown_grace_period = { total_seconds = 30, critical_pods_seconds = 30 }
  }

  expect_failures = [var.spot_shutdown_grace_period]
}

run "rejects_critical_pods_above_120" {
  command = plan

  variables {
    spot_shutdown_grace_period = { total_seconds = 120, critical_pods_seconds = 121 }
  }

  expect_failures = [var.spot_shutdown_grace_period]
}

run "rejects_negative_critical_pods" {
  command = plan

  variables {
    spot_shutdown_grace_period = { critical_pods_seconds = -1 }
  }

  expect_failures = [var.spot_shutdown_grace_period]
}

run "spot_shutdown_needs_gke_1_35" {
  command = plan

  variables {
    worker_node_pool   = { enabled = true, spot = true }
    kubernetes_version = "1.34"
  }

  expect_failures = [var.kubernetes_version]
}

run "old_gke_is_fine_with_only_a_spot_system_pool" {
  command = plan

  variables {
    system_node_pool   = { spot = true }
    kubernetes_version = "1.34"
  }

  assert {
    condition     = local.node_pools[0].spot && length(local.node_pools) == 1
    error_message = "the system pool never gets the shutdown settings, so a spot system pool alone plans on 1.34"
  }
}

run "old_gke_is_fine_without_spot_pools" {
  command = plan

  variables {
    kubernetes_version = "1.34"
  }

  assert {
    condition     = !local.node_pools[0].spot
    error_message = "an on-demand cluster on 1.34 plans: the requirement only applies to spot pools"
  }
}

run "old_gke_is_fine_with_a_disabled_spot_pool" {
  command = plan
  variables {
    kubernetes_version = "1.34"
    worker_node_pool   = { enabled = false, spot = true }
    gpu_node_pool      = { enabled = false, spot = true }
  }
  assert {
    condition     = alltrue([for p in local.node_pools : !p.spot])
    error_message = "a pool that is not created is not a spot pool, so the 1.35 requirement does not apply"
  }
}

run "default_kubernetes_version_supports_spot_shutdown" {
  command = plan

  assert {
    condition     = tonumber(split(".", var.kubernetes_version)[1]) >= 35
    error_message = "the default control plane must be 1.35 or newer, the first with spot node graceful shutdown"
  }
}

run "rejects_fractional_total" {
  command = plan

  variables {
    spot_shutdown_grace_period = { total_seconds = 30.5, critical_pods_seconds = 0 }
  }

  expect_failures = [var.spot_shutdown_grace_period]
}

run "rejects_fractional_critical_pods" {
  command = plan

  variables {
    spot_shutdown_grace_period = { total_seconds = 120, critical_pods_seconds = 15.5 }
  }

  expect_failures = [var.spot_shutdown_grace_period]
}

# Cloud Storage refuses bucket names that start with "goog" or contain "google", and name prefixes the buckets.
run "rejects_name_starting_with_goog" {
  command = plan

  variables {
    name = "goog-flyte"
  }

  expect_failures = [var.name]
}

run "rejects_name_containing_google" {
  command = plan

  variables {
    name = "my-google-flyte"
  }

  expect_failures = [var.name]
}

run "accepts_name_with_go_and_og" {
  command = plan

  variables {
    name = "go-flyte-og"
  }

  assert {
    condition     = local.labels["stack"] == "go-flyte-og"
    error_message = "only names starting with goog or containing google are refused"
  }
}

# regional = false is GKE's free-tier path: one control plane, in the first zone, and one zone of nodes.
run "zonal_cluster_has_one_zone" {
  command = plan

  variables {
    regional = false
  }

  assert {
    condition     = !local.regional
    error_message = "regional = false must reach module.gke as regional = false"
  }

  assert {
    condition     = jsonencode(local.zones) == jsonencode(["zone-a"])
    error_message = "a zonal cluster defaults to the first zone that is UP, and no more"
  }
}

run "zonal_cluster_uses_the_zones_it_is_given" {
  command = plan

  variables {
    regional = false
    zones    = ["zone-b"]
  }

  assert {
    condition     = jsonencode(local.zones) == jsonencode(["zone-b"])
    error_message = "zones overrides the default for a zonal cluster too"
  }
}

run "system_pool_boot_disk_is_configurable" {
  command = plan

  variables {
    system_node_pool = { disk_size_gb = 30 }
  }

  assert {
    condition     = local.node_pools[0].disk_size_gb == 30
    error_message = "system_node_pool.disk_size_gb must reach the system pool passed to the module"
  }
}

run "dataplane_v2_off_uses_calico" {
  command = plan

  variables {
    enable_dataplane_v2 = false
  }

  assert {
    condition     = local.cluster_security.datapath_provider == "DATAPATH_PROVIDER_UNSPECIFIED" && local.cluster_security.network_policy
    error_message = "without Dataplane V2 the legacy datapath is used and the Calico addon enforces NetworkPolicy instead"
  }
}

run "autoscaling_profile_is_configurable" {
  command = plan

  variables {
    autoscaling_profile = "OPTIMIZE_UTILIZATION"
  }

  assert {
    condition     = local.cluster_autoscaling.autoscaling_profile == "OPTIMIZE_UTILIZATION" && !local.cluster_autoscaling.enabled
    error_message = "the profile reaches the module without turning node auto-provisioning on"
  }
}

run "rejects_unknown_autoscaling_profile" {
  command = plan

  variables {
    autoscaling_profile = "SPEED"
  }

  expect_failures = [var.autoscaling_profile]
}

run "gvisor_pool" {
  command = plan

  variables {
    gvisor_node_pool = { enabled = true, max_nodes_per_zone = 2 }
  }

  assert {
    condition     = [for p in local.node_pools : p.name] == ["system", "gvisor-pool"]
    error_message = "the gVisor pool is added after the system pool"
  }

  assert {
    condition = (
      local.gvisor_pool.sandbox_enabled &&
      local.gvisor_pool.image_type == "COS_CONTAINERD" &&
      local.gvisor_pool.spot &&
      local.gvisor_pool.min_count == 0 &&
      local.gvisor_pool.max_count == 2 &&
      local.gvisor_pool.machine_type == "c3d-standard-4" &&
      local.gvisor_pool.disk_size_gb == 50 &&
      local.gvisor_pool.disk_type == "pd-balanced"
    )
    error_message = "the gVisor pool is a Spot GKE Sandbox pool on COS, from zero, with the pd-balanced boot disk C3D needs"
  }

  # GKE adds the taint and the label itself; a taint here would be a second copy.
  assert {
    condition     = !contains(keys(local.node_pools_taints), "gvisor-pool") && !contains(keys(local.gvisor_pool), "enable_nested_virtualization")
    error_message = "the gVisor pool is tainted by GKE, not by this root, and does not need nested virtualization"
  }

  assert {
    condition     = local.gvisor_pool.shutdown_grace_period_seconds == 120 && local.gvisor_pool.cpu_manager_policy == "none"
    error_message = "the gVisor pool gets the Spot pools' graceful shutdown settings"
  }
}

run "microvm_pool" {
  command = plan

  variables {
    microvm_node_pool = { enabled = true }
  }

  assert {
    condition     = [for p in local.node_pools : p.name] == ["system", "microvm-pool"]
    error_message = "the microVM pool is added after the system pool"
  }

  assert {
    condition = (
      local.microvm_pool.enable_nested_virtualization &&
      local.microvm_pool.image_type == "UBUNTU_CONTAINERD" &&
      local.microvm_pool.spot &&
      local.microvm_pool.min_count == 0 &&
      local.microvm_pool.max_count == 1 &&
      local.microvm_pool.machine_type == "n2-standard-4" &&
      local.microvm_pool.disk_type == "pd-balanced" &&
      !contains(keys(local.microvm_pool), "sandbox_enabled")
    )
    error_message = "the microVM pool is a Spot Ubuntu pool with nested virtualization, from zero, and is not a GKE Sandbox pool"
  }

  assert {
    condition = (
      jsonencode(local.node_pools_taints) == jsonencode({ "microvm-pool" = [{ key = "sandbox.flyte.org/runtime", value = "kata", effect = "NO_SCHEDULE" }] }) &&
      jsonencode(local.node_pools_labels) == jsonencode({ "microvm-pool" = { "sandbox.flyte.org/runtime" = "kata" } })
    )
    error_message = "the microVM pool is tainted and labelled sandbox.flyte.org/runtime=kata"
  }
}

run "both_sandbox_pools_on_a_zonal_cluster" {
  command = plan

  variables {
    regional          = false
    gvisor_node_pool  = { enabled = true }
    microvm_node_pool = { enabled = true }
  }

  assert {
    condition     = [for p in local.node_pools : p.name] == ["system", "gvisor-pool", "microvm-pool"]
    error_message = "both sandbox pools can exist together"
  }
}

run "sandbox_pools_need_gke_1_35_for_shutdown_settings" {
  command = plan

  variables {
    gvisor_node_pool   = { enabled = true }
    kubernetes_version = "1.34"
  }

  expect_failures = [var.kubernetes_version]
}

run "rejects_microvm_machine_without_nested_virtualization" {
  command = plan

  variables {
    microvm_node_pool = { enabled = true, machine_type = "e2-standard-4" }
  }

  expect_failures = [var.microvm_node_pool]
}

run "rejects_amd_microvm_machine" {
  command = plan

  variables {
    microvm_node_pool = { enabled = true, machine_type = "n2d-standard-4" }
  }

  expect_failures = [var.microvm_node_pool]
}

run "rejects_hyperdisk_only_gvisor_machine" {
  command = plan

  variables {
    gvisor_node_pool = { enabled = true, machine_type = "n4-standard-4" }
  }

  expect_failures = [var.gvisor_node_pool]
}

run "gvisor_accepts_e2_and_n2" {
  command = plan

  variables {
    gvisor_node_pool = { enabled = true, machine_type = "e2-standard-4" }
  }

  assert {
    condition     = local.gvisor_pool.machine_type == "e2-standard-4"
    error_message = "gVisor runs on E2 too: only nested virtualization excludes it"
  }
}
