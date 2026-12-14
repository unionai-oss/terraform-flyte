# The sandbox runtimes (main.tf): Kata Containers and its RuntimeClass appear only when the infra root created the
# microVM pool, and the sandbox_runtime_classes output names what a pod asks for.

mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "random" {}
mock_provider "time" {}

variables {
  oauth_client_secret           = join("", ["placeholder"])
  tailscale_oauth_client_secret = join("", ["placeholder"])
}

run "no_kata_without_the_microvm_pool" {
  command = plan

  override_data {
    target = data.terraform_remote_state.infra
    values = {
      outputs = { for k, v in jsondecode(file("tests/fixtures/tailscale.json")) : k => v if v != null }
    }
  }

  assert {
    condition     = length(helm_release.kata_deploy) == 0 && length(kubernetes_manifest.kata_runtime_class) == 0
    error_message = "without the pool there is no kata-deploy release and no RuntimeClass"
  }

  assert {
    condition     = jsonencode(output.sandbox_runtime_classes) == jsonencode({ gvisor = null, microvm = null })
    error_message = "without the pools there are no RuntimeClass names to give"
  }
}

run "kata_on_the_microvm_pool" {
  command = plan

  override_data {
    target = data.terraform_remote_state.infra
    values = {
      outputs = merge(
        { for k, v in jsondecode(file("tests/fixtures/tailscale.json")) : k => v if v != null },
        {
          sandbox_runtimes = {
            gvisor = { enabled = true }
            microvm = {
              enabled       = true
              node_selector = { "sandbox.flyte.org/runtime" = "kata" }
              toleration    = { key = "sandbox.flyte.org/runtime", operator = "Equal", value = "kata", effect = "NoSchedule" }
            }
          }
        },
      )
    }
  }

  # The installer runs only on the pool, and is let past its taint.
  assert {
    condition = (
      yamldecode(helm_release.kata_deploy[0].values[0]).nodeSelector == { "sandbox.flyte.org/runtime" = "kata" } &&
      yamldecode(helm_release.kata_deploy[0].values[0]).tolerations == [{ key = "sandbox.flyte.org/runtime", operator = "Equal", value = "kata", effect = "NoSchedule" }] &&
      yamldecode(helm_release.kata_deploy[0].values[0]).deploymentMode == "daemonset"
    )
    error_message = "kata-deploy is a DaemonSet restricted to the microVM pool by its label and taint"
  }

  # Exactly one shim, Cloud Hypervisor on runtime-rs, and it is also the default: the installer exits when the default
  # shim is not an enabled one, and the chart's default is qemu-runtime-rs.
  assert {
    condition = (
      yamldecode(helm_release.kata_deploy[0].values[0]).shims == { disableAll = true, "clh-runtime-rs" = { enabled = true } } &&
      yamldecode(helm_release.kata_deploy[0].values[0]).defaultShim == { amd64 = "clh-runtime-rs" }
    )
    error_message = "kata-deploy installs only clh-runtime-rs, and makes it the default shim"
  }

  # Its own RuntimeClass is off: it cannot carry the toleration the pool's taint needs.
  assert {
    condition     = yamldecode(helm_release.kata_deploy[0].values[0]).runtimeClasses.enabled == false
    error_message = "the chart's RuntimeClass is replaced by the one with scheduling tolerations"
  }

  assert {
    condition     = helm_release.kata_deploy[0].repository == "oci://ghcr.io/kata-containers/kata-deploy-charts" && helm_release.kata_deploy[0].chart == "kata-deploy" && helm_release.kata_deploy[0].version == "4.4.0"
    error_message = "the upstream kata-deploy chart, pinned"
  }

  assert {
    condition = (
      kubernetes_manifest.kata_runtime_class[0].manifest.metadata.name == "kata-clh" &&
      kubernetes_manifest.kata_runtime_class[0].manifest.handler == "kata-clh-runtime-rs" &&
      kubernetes_manifest.kata_runtime_class[0].manifest.overhead.podFixed.memory == "130Mi"
    )
    error_message = "the RuntimeClass kata-clh runs Cloud Hypervisor (kata-clh-runtime-rs), with the VMM's overhead"
  }

  # So that a pod naming the RuntimeClass lands on the pool without a toleration of its own. Exactly the pool's label:
  # anything only a running node carries (katacontainers.io/kata-runtime) would stop the pool scaling up from zero.
  assert {
    condition = (
      kubernetes_manifest.kata_runtime_class[0].manifest.scheduling.nodeSelector == { "sandbox.flyte.org/runtime" = "kata" } &&
      length(kubernetes_manifest.kata_runtime_class[0].manifest.scheduling.tolerations) == 1 &&
      kubernetes_manifest.kata_runtime_class[0].manifest.scheduling.tolerations[0].key == "sandbox.flyte.org/runtime" &&
      kubernetes_manifest.kata_runtime_class[0].manifest.scheduling.tolerations[0].effect == "NoSchedule"
    )
    error_message = "the RuntimeClass carries the pool's node selector and toleration"
  }

  assert {
    condition     = jsonencode(output.sandbox_runtime_classes) == jsonencode({ gvisor = "gvisor", microvm = "kata-clh" })
    error_message = "the factory reads gvisor and kata-clh from the output"
  }
}

run "gvisor_alone_installs_nothing" {
  command = plan

  override_data {
    target = data.terraform_remote_state.infra
    values = {
      outputs = merge(
        { for k, v in jsondecode(file("tests/fixtures/tailscale.json")) : k => v if v != null },
        { sandbox_runtimes = { gvisor = { enabled = true }, microvm = { enabled = false, node_selector = {}, toleration = {} } } },
      )
    }
  }

  assert {
    condition     = length(helm_release.kata_deploy) == 0 && jsonencode(output.sandbox_runtime_classes) == jsonencode({ gvisor = "gvisor", microvm = null })
    error_message = "gVisor's RuntimeClass is GKE's own: nothing is installed for it"
  }
}
