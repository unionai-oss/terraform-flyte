# The helm base: how this root finds the infra root and reaches the cluster it built. It declares no cloud provider.
# The product release lives in the product file of this root (flyte.tf, dataplane.tf).

# Everything this root knows about the cloud comes from the infra root's outputs. Nothing is entered by hand.
data "terraform_remote_state" "infra" {
  backend = var.infra_state.backend
  # Relative to the working directory, which is helm/ under `terraform -chdir=<cloud>/helm`.
  config = var.infra_state.config == null ? { path = "../infra/terraform.tfstate" } : var.infra_state.config
}

locals {
  # Read in one place: checks.sh requires every local.infra.<name> to be an infra output.
  infra = data.terraform_remote_state.infra.outputs

  # The RuntimeClass a pod names to run in each sandbox, for the output of the same name. gvisor is GKE's own, created
  # with the node pool; kata is created below. null when the pool does not exist, so a consumer can tell.
  sandbox_runtime_classes = {
    gvisor  = local.infra.sandbox_runtimes.gvisor.enabled ? "gvisor" : null
    microvm = local.infra.sandbox_runtimes.microvm.enabled ? "kata-clh" : null
  }
}

# Short-lived tokens from gke-gcloud-auth-plugin, so no cluster credential is written to plan or state and none expires
# during the chart's 15-minute wait. --use_application_default_credentials makes it use Application Default
# Credentials, the same login as the infra root's google provider, rather than gcloud's own account. The endpoint
# output is a bare IP address. Remote state drops the sensitive mark, so it is put back here.
provider "kubernetes" {
  host                   = "https://${sensitive(local.infra.cluster_endpoint)}"
  cluster_ca_certificate = base64decode(sensitive(local.infra.cluster_ca_certificate))

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "gke-gcloud-auth-plugin"
    args        = ["--use_application_default_credentials"]
  }
}

provider "helm" {
  kubernetes = {
    host                   = "https://${sensitive(local.infra.cluster_endpoint)}"
    cluster_ca_certificate = base64decode(sensitive(local.infra.cluster_ca_certificate))

    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "gke-gcloud-auth-plugin"
      args        = ["--use_application_default_credentials"]
    }
  }
}

# No NVIDIA device plugin here, unlike the aws and azure helm bases: GKE installs the driver (the GPU pool's
# gpu_driver_version in ../infra/main.tf) and runs the device plugin itself on GPU nodes.

# Kata Containers on the microVM pool, only when the infra root created it. The upstream kata-deploy chart installs the
# runtime on each node of the pool: 4.4.0 is the release of 2026-11-17
# (https://github.com/kata-containers/kata-containers/releases/tag/4.4.0), published as an OCI chart at the repository
# below.
resource "helm_release" "kata_deploy" {
  # Only with the pool.
  count = local.infra.sandbox_runtimes.microvm.enabled ? 1 : 0

  name       = "kata-deploy"
  namespace  = "kube-system"
  repository = "oci://ghcr.io/kata-containers/kata-deploy-charts"
  chart      = "kata-deploy"
  version    = "4.4.0"

  values = [yamlencode({
    # A DaemonSet, not the chart's default install Jobs: those run only at install and upgrade, and this pool is Spot
    # and scales from zero, so a node that joins later would never get Kata.
    deploymentMode = "daemonset"

    # Only the microVM pool: its label selects the nodes and the toleration admits the installer past its taint.
    nodeSelector = local.infra.sandbox_runtimes.microvm.node_selector
    tolerations  = [local.infra.sandbox_runtimes.microvm.toleration]

    # One shim: Cloud Hypervisor on the Rust runtime (runtime-rs), handler kata-clh-runtime-rs. Cloud Hypervisor is
    # the VMM GKE's own microvm sandbox type runs; runtime-rs because the chart marks the Go runtime deprecated (no new
    # features). Not Firecracker: gcp/README.md, Sandbox node pools.
    shims = {
      disableAll     = true
      clh-runtime-rs = { enabled = true }
    }
    # The chart's default shim is qemu-runtime-rs, and the installer exits when the default is not one of the enabled
    # shims (seen in a live test: CrashLoopBackOff, nothing installed).
    defaultShim = { amd64 = "clh-runtime-rs" }

    # The chart's RuntimeClass cannot carry a toleration (its scheduling block is only a node selector), so the
    # manifest below replaces it.
    runtimeClasses = { enabled = false }
  })]
}

# A manifest, not kubernetes_runtime_class_v1: that resource has only a name and a handler, with no overhead or
# scheduling block, and the scheduling block is what this RuntimeClass is for.
resource "kubernetes_manifest" "kata_runtime_class" {
  # Only with the pool.
  count = local.infra.sandbox_runtimes.microvm.enabled ? 1 : 0

  manifest = {
    apiVersion = "node.k8s.io/v1"
    kind       = "RuntimeClass"
    metadata   = { name = local.sandbox_runtime_classes.microvm }
    handler    = "kata-clh-runtime-rs"

    # What the chart's own RuntimeClass for this shim reserves for the VMM, which runs inside the pod's cgroup: without it
    # the scheduler would count only the containers, and the VM would be killed for memory it was not budgeted.
    overhead = { podFixed = { cpu = "250m", memory = "130Mi" } }

    # A pod that names this RuntimeClass lands on the microVM pool with no toleration of its own. It selects only on
    # the pool's own label, which the cluster autoscaler reads from the node pool template. Not on the
    # katacontainers.io/kata-runtime=true label the chart's RuntimeClass uses: kata-deploy sets that only on a running
    # node, so a pool at zero would never scale up for it (seen in a live test). A pod that reaches a new
    # node before kata-deploy has installed the shim waits in ContainerCreating while the kubelet retries the sandbox.
    scheduling = {
      nodeSelector = local.infra.sandbox_runtimes.microvm.node_selector
      tolerations  = [local.infra.sandbox_runtimes.microvm.toleration]
    }
  }

  # The chart removes Kata from the nodes when it is destroyed; the RuntimeClass goes first, so nothing can still ask for
  # a runtime that is being taken away.
  depends_on = [helm_release.kata_deploy]
}
