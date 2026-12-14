# Tailscale add-on: its validations, and the settings the helm root installs the operator and the tailnet Ingress from
# (../helm/tailscale.tf).

mock_provider "google" {
  mock_data "google_compute_zones" {
    defaults = { names = ["zone-a", "zone-b", "zone-c", "zone-d"] }
  }
}
mock_provider "google-beta" {}
mock_provider "random" {}

# hex is computed, so it is unknown during plan unless overridden there.
override_resource {
  target          = random_id.suffix
  override_during = plan
  values          = { hex = "abcd1234" }
}

# The module's endpoint_dns output indexes a block that mock providers leave empty.
override_module {
  target = module.gke
  outputs = {
    ca_certificate     = "Y2E="
    endpoint           = "192.0.2.1"
    identity_namespace = "example-project.svc.id.goog"
    name               = "test-flyte"
    service_account    = "node@example-project.iam.gserviceaccount.com"
  }
}

# Known module outputs, so assertions can compare references to them (a mocked module output is unknown at plan time).
override_module {
  target = module.network
  outputs = {
    network_name      = "test-flyte"
    network_self_link = "projects/example-project/global/networks/test-flyte"
    subnets_names     = ["test-flyte-nodes"]
    subnets_ids       = ["projects/example-project/regions/example-region1/subnetworks/test-flyte-nodes"]
  }
}

override_resource {
  target          = random_password.database
  override_during = plan
  values          = { result = join("", ["database", "password"]) }
}

variables {
  name                       = "test-flyte"
  project_id                 = "test-project"
  region                     = "example-region1"
  master_authorized_networks = [{ cidr_block = "203.0.113.0/24", display_name = "office" }]
  exposure                   = "public"
  public                     = { hostname = "flyte.example.com", acme_email = "admin@example.com" }
  oauth                      = { allowed_email_domains = ["example.com"] }
  oauth_client_id            = "example-client-id.apps.googleusercontent.com"
}

run "off_by_default" {
  command = plan

  assert {
    condition     = !var.enable_tailscale && !output.enable_tailscale
    error_message = "the Tailscale add-on is off by default"
  }
}

run "settings_are_passed_through" {
  command = plan

  variables {
    exposure         = "tailscale"
    enable_tailscale = true
    tailscale = {
      tailnet         = "example-tailnet"
      oauth_client_id = "client-id"
      flyte_hostname  = "flyte-prod"
      tags            = ["tag:k8s", "tag:flyte"]
    }
  }

  assert {
    condition     = output.enable_tailscale && output.tailscale.flyte_hostname == "flyte-prod" && output.tailscale.mcp_hostname == "flyte-mcp"
    error_message = "the helm root gets the add-on switch and its settings with their defaults applied"
  }

  assert {
    condition     = output.tailscale.tags == tolist(["tag:k8s", "tag:flyte"]) && output.flyte_url == "https://flyte-prod.example-tailnet.ts.net"
    error_message = "the tags reach the operator, and the hostname decides the URL"
  }
}

run "tailscale_mode_requires_the_add_on" {
  command = plan

  variables {
    exposure  = "tailscale"
    tailscale = { tailnet = "example-tailnet", oauth_client_id = "client-id" }
  }

  expect_failures = [var.enable_tailscale]
}

run "add_on_requires_the_client_id" {
  command = plan

  variables {
    enable_tailscale = true
    tailscale        = { tailnet = "example-tailnet" }
  }

  expect_failures = [var.tailscale]
}

run "tailscale_mode_requires_the_tailnet" {
  command = plan

  variables {
    exposure         = "tailscale"
    enable_tailscale = true
    tailscale        = { oauth_client_id = "client-id" }
  }

  expect_failures = [var.tailscale]
}
