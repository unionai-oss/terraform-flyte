# Exposure modes (exposure.tf): the validations, the resolved mode and the URL. The front door is the helm root's.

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

run "rejects_unknown_exposure" {
  command = plan

  variables {
    exposure = "internal"
  }

  expect_failures = [var.exposure]
}

run "public_requires_hostname_and_email" {
  command = plan

  variables {
    exposure = "public"
    public   = {}
  }

  expect_failures = [var.public]
}

run "public_rejects_oauth_false" {
  command = plan

  variables {
    enable_oauth = false
  }

  expect_failures = [var.enable_oauth]
}

run "public" {
  command = plan

  assert {
    condition     = local.public && local.oauth
    error_message = "public implies OAuth"
  }

  assert {
    condition     = output.exposure == "public" && output.oauth_enabled
    error_message = "the helm root gets the mode and that OAuth is on"
  }

  assert {
    condition     = local.flyte_url == "https://flyte.example.com" && output.flyte_url == "https://flyte.example.com"
    error_message = "the public URL is the hostname"
  }

  assert {
    condition     = output.oauth_callback_url == "https://flyte.example.com/oauth2/callback"
    error_message = "the callback URL is under the public host"
  }

  assert {
    condition     = output.public == var.public && output.public.acme_email == "admin@example.com"
    error_message = "the helm root gets the hostname and the ACME contact"
  }

  assert {
    condition     = output.project_id == "test-project" && output.region == "example-region1"
    error_message = "the helm root gets the project and region"
  }
}

run "tailnet_url" {
  command = plan

  variables {
    exposure         = "tailscale"
    enable_tailscale = true
    tailscale        = { tailnet = "example-tailnet", oauth_client_id = "client-id" }
  }

  assert {
    condition     = !local.public && output.exposure == "tailscale"
    error_message = "the tailscale mode is not public"
  }

  assert {
    condition     = output.tailnet_domain == "example-tailnet.ts.net" && output.flyte_url == "https://flyte.${output.tailnet_domain}"
    error_message = "on the tailnet the URL is the flyte host under the MagicDNS domain"
  }
}
