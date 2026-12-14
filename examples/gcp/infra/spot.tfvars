# The cheapest install, for one person who accepts Spot preemptions: about $30 a month in us-central1 with nothing
# running, plus about $0.044 an hour per worker node while tasks run. The itemized estimate and its sources are in
# gcp/README.md (The cheapest install). What is traded away for the price:
#  - zonal control plane (regional = false): free under GKE's free tier for one zonal cluster per billing account, but
#    99.5% SLA instead of 99.95%, and the Kubernetes API is down while GKE upgrades the control plane;
#  - one Spot system node (e2-medium, shared-core, about 940m CPU allocatable): when Google reclaims it, Flyte is down
#    until GKE replaces the node; CPU beyond the one-vCPU baseline is a burst, not a guarantee;
#  - workers on Spot, scaling from zero: a task on a reclaimed node is retried by Flyte;
#  - db-f1-micro Cloud SQL (shared-core, 25 connections, no SLA, meant for test and development);
#  - the tailnet instead of a public load balancer (no forwarding rule to pay for).
# Defaults for everything else, so this is an opt-in: the defaults stay regional with three zones. Needs nothing beyond
# the Owner role on the project; the GPU pool and the factory bucket (factory.tfvars) are left out.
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

# Boot disks are pd-standard, billed by size. 30 GB: the images the system node pulls come to about 1.25 GB unpacked
# (flyte-binary, console, wait-for-db, Tailscale operator and proxy; gcp/README.md), and GKE holds back 10% of the disk
# for eviction and half of it for the system, so 30 GB leaves about 12 GB for pods.
system_node_pool = { machine_type = "e2-medium", node_count = 1, spot = true, disk_size_gb = 30 }

# Scales from zero: tasks are billed only while they run, because the system node is mostly taken by GKE's own pods.
# 50 GB: the task's own image and its scratch space, which is about 20 GB allocatable on a disk this size.
worker_node_pool = {
  enabled            = true
  spot               = true
  machine_type       = "e2-standard-2"
  disk_size_gb       = 50
  max_nodes_per_zone = 2
}

database = { tier = "db-f1-micro", disk_size_gb = 10 }

master_authorized_networks = [{ cidr_block = "192.0.2.10/32", display_name = "office" }]
