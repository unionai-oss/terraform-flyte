# The agent factory's cluster, rebuilt from nothing: everything on Spot, over the tailnet (tailnet access, so
# TF_VAR_tailscale_oauth_client_secret is needed in the helm root). Follows spot.tfvars for the cheap parts; this adds
# the factory's state bucket, the two sandbox pools its sealed sub-agents run in, and Dataplane V2 so the
# NetworkPolicies that deny those pods egress are enforced. Priced in gcp/README.md (The agent factory cluster); sandbox
# pools and how pods use them: Sandbox node pools. Nothing else to set.
name       = "acme-flyte"
project_id = "example-project"
region     = "us-central1"
regional   = false

exposure         = "tailscale"
enable_tailscale = true

tailscale = {
  tailnet         = "tail1234"
  oauth_client_id = "example-client-id"
}

# Fixed when the cluster is created. It is the default; written out because the sealed pods' isolation depends on it.
enable_dataplane_v2 = true

# Removes underused Spot nodes sooner than BALANCED, so a pool that scaled up for a burst of child actions goes back to
# zero quickly. Node auto-provisioning stays off.
autoscaling_profile = "OPTIMIZE_UTILIZATION"

# e2-standard-4 (4 vCPU, 16 GB) rather than the e2-medium of spot.tfvars: GKE's own pods, flyte-binary, the Tailscale
# operator and proxy, and the Kata installer's DaemonSet do not leave a shared-core node headroom once the factory's
# long-lived pods run beside them. Spot: when it is reclaimed Flyte is down until GKE replaces the node.
system_node_pool = { machine_type = "e2-standard-4", node_count = 1, spot = true, disk_size_gb = 50 }

# The child actions the factory submits (each asks for about 1-2 CPU and 1-8 Gi). One e2-standard-4 node holds about
# three of them, so 4 nodes is about a dozen at once; this is the spot pool max to tune, and the ceiling on its cost.
worker_node_pool = {
  enabled            = true
  spot               = true
  machine_type       = "e2-standard-4"
  disk_size_gb       = 50
  max_nodes_per_zone = 4
}

# Sealed sub-agents: gVisor (runtimeClassName gvisor) and microVM (runtimeClassName kata-clh). Spot, scaling from
# zero, so they cost nothing until a pod asks. One node each is the ceiling.
gvisor_node_pool  = { enabled = true, machine_type = "c3d-standard-4", max_nodes_per_zone = 1 }
microvm_node_pool = { enabled = true, machine_type = "n2-standard-4", max_nodes_per_zone = 1 }

enable_factory_bucket = true

database = { tier = "db-f1-micro", disk_size_gb = 10 }

master_authorized_networks = [{ cidr_block = "192.0.2.10/32", display_name = "office" }]
