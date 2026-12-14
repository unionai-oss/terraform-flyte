# Credentials come from Application Default Credentials (gcloud auth application-default login,
# GOOGLE_APPLICATION_CREDENTIALS or workload identity federation); none are set here.
provider "google" {
  project = var.project_id
  region  = var.region
}

# The network module declares google-beta; configured so it targets the same project.
provider "google-beta" {
  project = var.project_id
  region  = var.region
}

# No kubernetes provider is configured here. The GKE module declares one for its kube-system ConfigMaps
# (ip-masq-agent, kube-dns stub domains and upstream nameservers), but each is behind an input this root leaves at its
# default (configure_ip_masq, stub_domains, upstream_nameservers), so the module creates none and Terraform never
# starts the provider. Setting one of those inputs would need a provider configured from the cluster's outputs, the
# one-root pattern ../helm exists to avoid: put such objects in ../helm instead (CONVENTIONS.md section 10).

data "google_compute_zones" "available" {
  region = var.region
  status = "UP"
}

# Suffix for globally unique names (buckets).
resource "random_id" "suffix" {
  byte_length = 4
}

locals {
  labels = merge({ "managed-by" = "terraform", "stack" = var.name }, var.labels)

  # Named once, like cluster_security, because the tests cannot read module.gke's inputs.
  regional = var.regional

  # Regional: three zones give the three system nodes with one node per zone; a region with fewer zones gets all of
  # them. Zonal: one zone. The module puts the control plane in zones[0] and the rest in node_locations, so a longer
  # list in a zonal cluster spreads the nodes only. The default comes from a live lookup of the zones that are UP, so
  # it can change between plans; set zones to pin it.
  zones = coalesce(var.zones, slice(data.google_compute_zones.available.names, 0, min(var.regional ? 3 : 1, length(data.google_compute_zones.available.names))))

  # The security-relevant cluster inputs, named once because the tests replace module.gke and cannot read its inputs.
  # Private nodes keep node IPs off the internet; the API endpoint stays public but limited to the authorized networks.
  cluster_security = {
    enable_private_nodes       = true
    enable_private_endpoint    = false
    master_authorized_networks = var.master_authorized_networks
    identity_namespace         = "enabled"

    # Dataplane V2 (Cilium) enforces NetworkPolicy itself, and GKE rejects the Calico addon next to it, so the addon is
    # on only when Dataplane V2 is off: a cluster that is not given one still enforces the policies the factory's
    # sealed pods rely on. Both are fixed when the cluster is created (variables.tf).
    datapath_provider = var.enable_dataplane_v2 ? "ADVANCED_DATAPATH" : "DATAPATH_PROVIDER_UNSPECIFIED"
    network_policy    = !var.enable_dataplane_v2
  }

  # The cluster autoscaler's profile, named once for the same reason. enabled = false is node auto-provisioning (GKE
  # creating node pools of its own, which this stack's pools replace) and stays off; the module applies the profile
  # whether or not it is on.
  cluster_autoscaling = {
    enabled             = false
    autoscaling_profile = var.autoscaling_profile
    gpu_resources       = []
    auto_repair         = true
    auto_upgrade        = true
  }

  # Cloud NAT for the private nodes, named once for the same reason. The static 1,024-port default exhausts on
  # connection-heavy workloads; dynamic port allocation requires endpoint-independent mapping to be off.
  nat = {
    enable_dynamic_port_allocation      = true
    enable_endpoint_independent_mapping = false
    min_ports_per_vm                    = 32
  }

  # Node graceful shutdown on Spot pools: on preemption the kubelet gets this long to stop pods before the VM goes.
  # The module adds a kubelet_config block as soon as one of the shutdown keys is set, and that block's
  # cpu_manager_policy defaults to "static" (GKE's own default is "none"), so it is pinned to "none" here or setting
  # the grace period would silently change CPU pinning. Null leaves all of it out, which GKE versions before
  # 1.35.0-gke.1171000 need (variables.tf checks the version).
  # Built and applied with for expressions rather than conditionals: a conditional between this object and {} would
  # unify both to map(string) and turn the seconds into strings.
  spot_kubelet_config = { for k, v in {
    cpu_manager_policy                          = "none"
    shutdown_grace_period_seconds               = try(var.spot_shutdown_grace_period.total_seconds, null)
    shutdown_grace_period_critical_pods_seconds = try(var.spot_shutdown_grace_period.critical_pods_seconds, null)
  } : k => v if var.spot_shutdown_grace_period != null }

  # The system pool never gets the shutdown keys, even on Spot. It is node_pools[0], and the module copies the first
  # pool's kubelet settings, but not its spot flag, into the default node pool it creates with the cluster and then
  # removes (beta-private-cluster v47.0.0, cluster.tf, node_config of the cluster resource, from local.head_node_pool).
  # GKE rejects the cluster with "Shutdown_grace_period_seconds ... only supported on spot/preemptable nodes" (seen on a
  # live apply, gcp/README.md, Spot nodes and graceful shutdown). So a reclaimed system node gets GKE's default
  # shutdown handling; the worker, GPU and sandbox pools, where tasks run, keep the grace period.
  system_pool = {
    name              = "system"
    machine_type      = var.system_node_pool.machine_type
    autoscaling       = false
    node_count        = var.system_node_pool.node_count
    disk_size_gb      = var.system_node_pool.disk_size_gb
    spot              = var.system_node_pool.spot
    max_pods_per_node = 16
  }

  worker_pool = merge({
    name              = "worker"
    machine_type      = var.worker_node_pool.machine_type
    min_count         = 0
    max_count         = var.worker_node_pool.max_nodes_per_zone
    disk_size_gb      = var.worker_node_pool.disk_size_gb
    spot              = var.worker_node_pool.spot
    max_pods_per_node = 32
  }, { for k, v in local.spot_kubelet_config : k => v if var.worker_node_pool.spot })

  gpu_pool = merge({
    name               = "gpu"
    machine_type       = var.gpu_node_pool.machine_type
    accelerator_type   = var.gpu_node_pool.accelerator_type
    accelerator_count  = var.gpu_node_pool.accelerator_count
    gpu_driver_version = "DEFAULT"
    min_count          = 0
    max_count          = var.gpu_node_pool.max_nodes_per_zone
    disk_size_gb       = var.gpu_node_pool.disk_size_gb
    spot               = var.gpu_node_pool.spot
    max_pods_per_node  = 16
  }, { for k, v in local.spot_kubelet_config : k => v if var.gpu_node_pool.spot })

  # Image Builder (BuildKit) needs 4 CPU and 50Gi ephemeral storage, more than a system node has free.
  buildkit_pool = {
    name         = "buildkit-pool"
    machine_type = var.buildkit_node_pool.machine_type
    min_count    = 0
    max_count    = var.buildkit_node_pool.max_nodes_per_zone
    disk_size_gb = var.buildkit_node_pool.disk_size_gb
  }

  # Sandbox pools for the agent factory's sealed pods (README: Sandbox node pools). Spot always, with no option: these
  # pools only ever run short-lived untrusted work that is retried when a node is reclaimed.
  # The boot disk is pd-balanced because the default, pd-standard, is not offered on C3D and the newer series (the
  # variables check the machine type). The graceful-shutdown settings are the Spot pools' common ones.
  #
  # GKE Sandbox: gVisor needs COS with containerd. GKE itself taints the nodes sandbox.gke.io/runtime=gvisor:NoSchedule,
  # labels them, and ships the RuntimeClass "gvisor" that adds the matching selector and toleration to a pod that names
  # it, so there is deliberately no taint here: a second, equal one would only drift from GKE's.
  gvisor_pool = merge({
    name              = "gvisor-pool"
    machine_type      = var.gvisor_node_pool.machine_type
    min_count         = 0
    max_count         = var.gvisor_node_pool.max_nodes_per_zone
    disk_size_gb      = var.gvisor_node_pool.disk_size_gb
    disk_type         = "pd-balanced"
    image_type        = "COS_CONTAINERD"
    sandbox_enabled   = true
    spot              = true
    max_pods_per_node = 32
  }, local.spot_kubelet_config)

  # microVM (Kata Containers): GKE does not taint or label this pool, so this root does, and the helm root reads the
  # same values from the sandbox_runtimes output for the RuntimeClass's scheduling block. Kata's installer writes the
  # runtime into the host's containerd configuration, which COS does not let it do (its root filesystem is read-only),
  # hence Ubuntu. Nested virtualization is what lets the guest kernel use KVM inside a VM.
  # The pool's taint, as the Google provider spells it.
  microvm_taint = { key = "sandbox.flyte.org/runtime", value = "kata", effect = "NO_SCHEDULE" }
  microvm_scheduling = {
    labels = { (local.microvm_taint.key) = local.microvm_taint.value }
    taint  = local.microvm_taint
    # The same taint as Kubernetes spells it: the toleration the helm root puts on the RuntimeClass and the installer.
    toleration = {
      key      = local.microvm_taint.key
      operator = "Equal"
      value    = local.microvm_taint.value
      effect   = { NO_SCHEDULE = "NoSchedule", PREFER_NO_SCHEDULE = "PreferNoSchedule", NO_EXECUTE = "NoExecute" }[local.microvm_taint.effect]
    }
  }

  microvm_pool = merge({
    name                         = "microvm-pool"
    machine_type                 = var.microvm_node_pool.machine_type
    min_count                    = 0
    max_count                    = var.microvm_node_pool.max_nodes_per_zone
    disk_size_gb                 = var.microvm_node_pool.disk_size_gb
    disk_type                    = "pd-balanced"
    image_type                   = "UBUNTU_CONTAINERD"
    enable_nested_virtualization = true
    spot                         = true
    max_pods_per_node            = 32
  }, local.spot_kubelet_config)

  # Optional pools are included only when enabled; the system pool is always present.
  node_pools = concat(
    [local.system_pool],
    var.worker_node_pool.enabled ? [local.worker_pool] : [],
    var.gpu_node_pool.enabled ? [local.gpu_pool] : [],
    var.buildkit_node_pool.enabled ? [local.buildkit_pool] : [],
    var.gvisor_node_pool.enabled ? [local.gvisor_pool] : [],
    var.microvm_node_pool.enabled ? [local.microvm_pool] : [],
  )

  # Keyed by pool name, as the module wants; a key for a pool that is not created is ignored, but is left out anyway.
  node_pools_labels = var.microvm_node_pool.enabled ? { (local.microvm_pool.name) = local.microvm_scheduling.labels } : {}
  node_pools_taints = var.microvm_node_pool.enabled ? { (local.microvm_pool.name) = [local.microvm_scheduling.taint] } : {}
}

resource "google_project_service" "apis" {
  # One resource per API the base and the product layer call.
  for_each = toset([
    "artifactregistry.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "compute.googleapis.com",
    "container.googleapis.com",
    "iam.googleapis.com",
    "iamcredentials.googleapis.com",
    "storage.googleapis.com",
  ])

  service            = each.value
  disable_on_destroy = false
}

module "network" {
  source  = "terraform-google-modules/network/google"
  version = "18.3.1"

  project_id   = var.project_id
  network_name = var.name

  subnets = [{
    subnet_name           = "${var.name}-nodes"
    subnet_ip             = var.nodes_cidr
    subnet_region         = var.region
    subnet_private_access = true
  }]

  secondary_ranges = {
    "${var.name}-nodes" = [
      { range_name = "pods", ip_cidr_range = var.pods_cidr },
      { range_name = "services", ip_cidr_range = var.services_cidr },
    ]
  }

  # The Compute API must be on before the first VPC call.
  depends_on = [google_project_service.apis]
}

# The network module has no NAT; private nodes reach the internet through Cloud NAT from the sibling module of
# the same family.
module "router" {
  source  = "terraform-google-modules/cloud-router/google"
  version = "9.1.0"

  project_id = var.project_id
  name       = "${var.name}-router"
  region     = var.region
  network    = module.network.network_name

  nats = [{
    name                               = "${var.name}-nat"
    nat_ip_allocate_option             = "AUTO_ONLY"
    source_subnetwork_ip_ranges_to_nat = "LIST_OF_SUBNETWORKS"

    enable_dynamic_port_allocation      = local.nat.enable_dynamic_port_allocation
    enable_endpoint_independent_mapping = local.nat.enable_endpoint_independent_mapping
    min_ports_per_vm                    = local.nat.min_ports_per_vm

    # Errors only: the default logs every connection.
    log_config = { enable = true, filter = "ERRORS_ONLY" }

    subnetworks = [{
      name                    = module.network.subnets_ids[0]
      source_ip_ranges_to_nat = ["ALL_IP_RANGES"]
    }]
  }]
}

# The beta variant: GKE Sandbox's node pool setting (sandbox_enabled) is only in it, and it needs google-beta, which this
# root already configures. Same module version as before; the resource addresses differ, so moving to it rebuilds the
# cluster (README: Upgrading).
module "gke" {
  source  = "terraform-google-modules/kubernetes-engine/google//modules/beta-private-cluster"
  version = "47.0.0"

  project_id        = var.project_id
  name              = var.name
  region            = var.region
  regional          = local.regional
  zones             = local.zones
  network           = module.network.network_name
  subnetwork        = module.network.subnets_names[0]
  ip_range_pods     = "pods"
  ip_range_services = "services"

  kubernetes_version  = var.kubernetes_version
  release_channel     = "REGULAR"
  deletion_protection = var.deletion_protection

  enable_private_nodes       = local.cluster_security.enable_private_nodes
  enable_private_endpoint    = local.cluster_security.enable_private_endpoint
  master_ipv4_cidr_block     = var.master_ipv4_cidr_block
  master_authorized_networks = local.cluster_security.master_authorized_networks

  # Cluster-wide, fixed at creation; 32 matches the worker pool.
  default_max_pods_per_node = 32

  # Workload Identity pool <project>.svc.id.goog.
  identity_namespace = local.cluster_security.identity_namespace

  # Dataplane V2 or Calico, never both (local.cluster_security); fixed at creation.
  datapath_provider = local.cluster_security.datapath_provider
  network_policy    = local.cluster_security.network_policy

  cluster_autoscaling = local.cluster_autoscaling

  # Node pools are separate resources in the module; the default one is dropped.
  remove_default_node_pool = true
  node_pools               = local.node_pools
  node_pools_labels        = local.node_pools_labels
  node_pools_taints        = local.node_pools_taints
  cluster_resource_labels  = local.labels

  # The module creates the node service account with the GKE logging and monitoring roles.
  create_service_account = true

  # On a private cluster the control plane reaches nodes only on 443 and 10250, so a pod's admission webhook (the
  # product's own pods run one on 9443) times out unless a firewall rule admits it. 8443 is the other common webhook
  # port (the module's default list also has 15017, Istio's, which nothing here uses).
  add_master_webhook_firewall_rules = true
  firewall_inbound_ports            = ["8443", "9443"]

  # NAT must exist before nodes boot, or they cannot pull their first images.
  depends_on = [module.router]
}
