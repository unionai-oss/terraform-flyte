# Plans the root against each examples/gcp/infra/*.tfvars; see the comment on the run below.

mock_provider "google" {
  mock_data "google_compute_zones" {
    defaults = { names = ["zone-a", "zone-b", "zone-c", "zone-d"] }
  }
}
mock_provider "google-beta" {}
mock_provider "random" {}

# The module's endpoint_dns output indexes a block that mock providers leave empty.
override_module {
  target = module.gke
  outputs = {
    ca_certificate     = "Y2E="
    endpoint           = "192.0.2.1"
    identity_namespace = "example-project.svc.id.goog"
    name               = "acme-flyte"
    service_account    = "node@example-project.iam.gserviceaccount.com"
  }
}

# hex is computed, so it is unknown during plan unless overridden there.
override_resource {
  target          = random_id.suffix
  override_during = plan
  values          = { hex = "abcd1234" }
}

# Plans the root against each examples/gcp/infra/*.tfvars (checks.sh makes its values each run's variables); every
# value comes from the example.
run "example_plans" {
  command = plan

  assert {
    condition     = output.region != ""
    error_message = "the example sets a region"
  }

  # No example sets data_retention_days, so every shipped configuration gets the default rule.
  assert {
    condition     = length(google_storage_bucket.this.lifecycle_rule) == 1 && one(one(google_storage_bucket.this.lifecycle_rule).action).type == "Delete" && one(one(google_storage_bucket.this.lifecycle_rule).condition).age == 30
    error_message = "every example gets the default rule: delete at 30 days; an example that sets data_retention_days needs its own assertion"
  }
}

# The cheapest path (examples/gcp/infra/spot.tfvars, priced in gcp/README.md). Every example is planned with this run,
# so what is asserted of spot.tfvars is keyed to the one thing only it sets, the shared-core system pool; the first
# assertion fails if spot.tfvars stops setting it, which would leave the rest vacuous.
run "spot_example_is_the_cheapest_path" {
  command = plan

  assert {
    # The first operand only gives the expression something from the configuration to refer to, which terraform test requires.
    condition     = var.system_node_pool != null && can(regex("(?m)^system_node_pool = \\{ machine_type = \"e2-medium\"", file("../../examples/gcp/infra/spot.tfvars")))
    error_message = "examples/gcp/infra/spot.tfvars must put the system pool on e2-medium"
  }

  # Zonal, so GKE's free tier covers the control plane, and one zone so the one node is the only node.
  assert {
    condition     = var.system_node_pool.machine_type != "e2-medium" || (!local.regional && length(local.zones) == 1)
    error_message = "the cheapest path is a zonal cluster with one zone"
  }

  assert {
    condition = var.system_node_pool.machine_type != "e2-medium" || (
      local.node_pools[0].machine_type == "e2-medium" &&
      local.node_pools[0].node_count == 1 &&
      local.node_pools[0].spot &&
      local.node_pools[0].disk_size_gb == 30
    )
    error_message = "the cheapest path's system pool is one e2-medium Spot node with a 30 GB boot disk"
  }

  assert {
    condition     = var.system_node_pool.machine_type != "e2-medium" || (var.database.tier == "db-f1-micro" && output.database_max_connections == 25)
    error_message = "the cheapest path's Cloud SQL tier is db-f1-micro"
  }

  # The worker pool is the only optional pool: Spot, scaling from zero, the type and disk the README prices.
  assert {
    condition = var.system_node_pool.machine_type != "e2-medium" || (
      var.worker_node_pool.enabled &&
      length(local.node_pools) == 2 &&
      local.worker_pool.spot &&
      local.worker_pool.min_count == 0 &&
      local.worker_pool.max_count == 2 &&
      local.worker_pool.machine_type == "e2-standard-2" &&
      local.worker_pool.disk_size_gb == 50
    )
    error_message = "the cheapest path's only optional pool is a Spot worker pool scaling from zero to two e2-standard-2 nodes with 50 GB disks"
  }

  # The tailnet, so there is no load balancer (forwarding rule) to pay for, and nothing else optional.
  assert {
    condition     = var.system_node_pool.machine_type != "e2-medium" || (var.exposure == "tailscale" && !var.enable_factory_bucket && var.database.disk_size_gb == 10)
    error_message = "the cheapest path is reached over the tailnet, with a 10 GB database disk and no factory bucket"
  }
}

# The agent factory's cluster (examples/gcp/infra/factory.tfvars, priced in gcp/README.md). Keyed to the one thing only it
# sets, the gVisor pool; the first assertion fails if factory.tfvars stops setting it, which would leave the rest vacuous.
run "factory_example_is_the_agent_factory_cluster" {
  command = plan

  assert {
    condition     = var.gvisor_node_pool != null && can(regex("(?m)^gvisor_node_pool +=", file("../../examples/gcp/infra/factory.tfvars")))
    error_message = "examples/gcp/infra/factory.tfvars must enable the gVisor pool"
  }

  # Zonal, us-central1's one zone, on the tailnet, Dataplane V2 and the cheaper-to-leave autoscaler profile.
  assert {
    condition = !var.gvisor_node_pool.enabled || (
      !local.regional &&
      length(local.zones) == 1 &&
      var.region == "us-central1" &&
      local.cluster_security.datapath_provider == "ADVANCED_DATAPATH" &&
      !local.cluster_security.network_policy &&
      local.cluster_autoscaling.autoscaling_profile == "OPTIMIZE_UTILIZATION" &&
      var.enable_factory_bucket &&
      var.database.tier == "db-f1-micro"
    )
    error_message = "the factory cluster is zonal in us-central1 with Dataplane V2, OPTIMIZE_UTILIZATION, the factory bucket and a small database"
  }

  # Every pool is Spot, and the pools have the shapes the README prices.
  assert {
    condition = !var.gvisor_node_pool.enabled || (
      [for p in local.node_pools : p.name] == ["system", "worker", "gvisor-pool", "microvm-pool"] &&
      alltrue([for p in local.node_pools : p.spot]) &&
      local.node_pools[0].machine_type == "e2-standard-4" &&
      local.worker_pool.machine_type == "e2-standard-4" &&
      local.worker_pool.max_count == 4 &&
      local.gvisor_pool.machine_type == "c3d-standard-4" &&
      local.gvisor_pool.max_count == 1 &&
      local.microvm_pool.machine_type == "n2-standard-4" &&
      local.microvm_pool.max_count == 1
    )
    error_message = "the factory cluster has an e2-standard-4 system pool, up to four e2-standard-4 workers, and one c3d-standard-4 gVisor and one n2-standard-4 microVM node, all Spot"
  }

  assert {
    condition     = !var.gvisor_node_pool.enabled || (output.sandbox_runtimes.gvisor.enabled && output.sandbox_runtimes.microvm.enabled)
    error_message = "the helm root is told both sandbox pools exist"
  }
}
