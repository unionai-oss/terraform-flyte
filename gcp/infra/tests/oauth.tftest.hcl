# OAuth (oauth.tf): Google is the identity provider and the client is yours, so this root only passes its ID through and
# builds the callback URL and the issuer. The proxy itself is the helm root's.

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

run "off_by_default_on_the_tailnet" {
  command = plan

  variables {
    exposure         = "tailscale"
    enable_tailscale = true
    tailscale        = { tailnet = "example-tailnet", oauth_client_id = "client-id" }
    oauth            = {}
    oauth_client_id  = null
  }

  assert {
    condition     = !local.oauth && !output.oauth_enabled
    error_message = "OAuth is off on the tailnet unless enable_oauth is set"
  }

  assert {
    condition     = output.oauth_client_id == null && output.oauth_callback_url == null && output.oauth_issuer_url == null
    error_message = "with OAuth off no client, callback or issuer is published"
  }
}

run "tailnet_oauth_can_be_switched_on" {
  command = plan

  variables {
    exposure         = "tailscale"
    enable_tailscale = true
    tailscale        = { tailnet = "example-tailnet", oauth_client_id = "client-id" }
    enable_oauth     = true
    oauth            = { allowed_emails = ["admin@example.com"] }
  }

  assert {
    condition     = local.oauth && output.oauth_enabled
    error_message = "enable_oauth = true turns OAuth on on the tailnet"
  }

  assert {
    condition     = output.oauth_callback_url == "https://flyte.example-tailnet.ts.net/oauth2/callback"
    error_message = "the callback URL is under the tailnet host"
  }

  assert {
    condition     = output.oauth_client_id == "example-client-id.apps.googleusercontent.com"
    error_message = "the OAuth client ID is passed through"
  }
}

run "public_passes_the_client_and_google_issuer" {
  command = plan

  assert {
    condition     = output.oauth_client_id == var.oauth_client_id
    error_message = "the helm root gets the client ID you created"
  }

  assert {
    condition     = output.oauth_issuer_url == "https://accounts.google.com"
    error_message = "Google's OIDC issuer"
  }

  assert {
    condition     = output.oauth == var.oauth && output.oauth.allowed_email_domains == tolist(["example.com"])
    error_message = "the allow lists reach the helm root's oauth2-proxy"
  }
}

run "rejects_empty_allow_lists" {
  command = plan

  variables {
    oauth = {}
  }

  expect_failures = [var.oauth]
}

run "tailnet_oauth_rejects_empty_allow_lists" {
  command = plan

  variables {
    exposure         = "tailscale"
    enable_tailscale = true
    tailscale        = { tailnet = "example-tailnet", oauth_client_id = "client-id" }
    enable_oauth     = true
    oauth            = {}
  }

  expect_failures = [var.oauth]
}

run "oauth_needs_a_client_id" {
  command = plan

  variables {
    oauth_client_id = null
  }

  expect_failures = [var.oauth_client_id]
}
