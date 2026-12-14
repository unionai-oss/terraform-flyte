# The helm base (main.tf): the provider configuration. There is no NVIDIA device plugin on GKE.

mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "random" {}
mock_provider "time" {}

# The infra root's outputs for a tailnet deployment (checks.sh keeps the keys equal to infra/outputs.tf, and
# infra/tests/contract.tftest.hcl the values). Null values are dropped, as state drops them: Terraform does not store
# a root output whose value is null, so the helm root never sees one.
override_data {
  target = data.terraform_remote_state.infra
  values = {
    outputs = { for k, v in jsondecode(file("tests/fixtures/tailscale.json")) : k => v if v != null }
  }
}

# Secrets are never in a fixture: the scenarios with Tailscale or OAuth require them, and they are set with TF_VAR_ in
# real use.
variables {
  oauth_client_secret           = join("", ["placeholder"])
  tailscale_oauth_client_secret = join("", ["placeholder"])
}

# Every check on these inputs shares one plan: each run block re-plans the whole root against the mocks.
run "providers_use_the_gke_auth_plugin" {
  command = plan

  # terraform test cannot read a provider's configuration, so its exec arguments are checked in main.tf's text: both
  # providers get short-lived tokens from gke-gcloud-auth-plugin with Application Default Credentials, and reach the
  # control plane's IP address over https.
  assert {
    condition     = length(regexall("(?m)^ +command += \"gke-gcloud-auth-plugin\"$", file("${path.module}/main.tf"))) == 2
    error_message = "the kubernetes and helm providers both run gke-gcloud-auth-plugin"
  }

  assert {
    condition     = length(regexall("(?m)^ +args += \\[\"--use_application_default_credentials\"\\]$", file("${path.module}/main.tf"))) == 2
    error_message = "both use the same Application Default Credentials as the infra root's google provider"
  }

  assert {
    condition     = length(regexall("(?m)^ +host += \"https://\\$\\{sensitive\\(local\\.infra\\.cluster_endpoint\\)\\}\"$", file("${path.module}/main.tf"))) == 2
    error_message = "both reach https://<the endpoint output>, which is a bare IP address, with its sensitive mark put back"
  }
}

run "no_device_plugin_release" {
  command = plan

  assert {
    condition     = !can(regex("(?m)^resource \"helm_release\" \"nvidia", file("${path.module}/main.tf")))
    error_message = "GKE installs the driver and runs the device plugin on GPU nodes itself"
  }
}
