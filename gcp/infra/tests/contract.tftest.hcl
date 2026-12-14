# The helm root's tests read this root's outputs from the fixtures in ../helm/tests/fixtures, one per scenario. This file
# plans this root with each scenario's inputs and requires every output to equal its fixture, so the helm tests cannot
# pass against outputs this root does not produce. A fixture key with no matching output fails the run, and so does an
# output with no fixture key (checks.sh also requires the fixture keys to be exactly the output names).
#
# Values that are unknown until apply (the cluster's name, endpoint and CA and the node service account, the Google
# service accounts' emails, the database's private IP and the generated passwords and names) are overridden with the
# fixture's own values, so for those this checks the wiring (which attribute reaches which output) and not the value.
# The region is example-region1 rather than a real one, so the fixtures read as placeholders.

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


# The inputs of the "public" scenario, against ../helm/tests/fixtures/public.json.
run "public" {
  command = plan

  variables {
    name                       = "test-flyte"
    project_id                 = "example-project"
    region                     = "example-region1"
    master_authorized_networks = [{ cidr_block = "203.0.113.0/24", display_name = "office" }]
    exposure                   = "public"
    public                     = { hostname = "flyte.example.com", acme_email = "admin@example.com" }
    oauth                      = { allowed_email_domains = ["example.com"] }
    oauth_client_id            = "example-client-id.apps.googleusercontent.com"
  }

  # The values this root cannot know at plan, from the fixture itself; everything else is computed by this root.
  override_module {
    target = module.gke
    outputs = {
      ca_certificate     = jsondecode(file("../helm/tests/fixtures/public.json")).cluster_ca_certificate
      endpoint           = jsondecode(file("../helm/tests/fixtures/public.json")).cluster_endpoint
      identity_namespace = "example-project.svc.id.goog"
      name               = jsondecode(file("../helm/tests/fixtures/public.json")).cluster_name
      service_account    = jsondecode(file("../helm/tests/fixtures/public.json")).node_service_account_email
    }
  }

  override_resource {
    target          = random_password.database
    override_during = plan
    values          = { result = jsondecode(file("../helm/tests/fixtures/public.json")).database_password }
  }

  override_resource {
    target          = google_sql_database_instance.this
    override_during = plan
    values          = { private_ip_address = jsondecode(file("../helm/tests/fixtures/public.json")).database_host }
  }

  override_resource {
    target          = google_service_account.workload["backend"]
    override_during = plan
    values = {
      email = jsondecode(file("../helm/tests/fixtures/public.json")).backend_service_account_email
      name  = "projects/example-project/serviceAccounts/${jsondecode(file("../helm/tests/fixtures/public.json")).backend_service_account_email}"
    }
  }

  override_resource {
    target          = google_service_account.workload["task"]
    override_during = plan
    values = {
      email = jsondecode(file("../helm/tests/fixtures/public.json")).task_service_account_email
      name  = "projects/example-project/serviceAccounts/${jsondecode(file("../helm/tests/fixtures/public.json")).task_service_account_email}"
    }
  }

  # jsonencode on both sides, because == finds a list and a tuple with the same elements different. Every output in
  # one object, so a failure shows the difference and a fixture key no output covers fails the run; the sensitive
  # ones on their own, since one sensitive value would hide the whole difference.
  assert {
    condition = jsonencode({
      backend_service_account_email = output.backend_service_account_email
      browser_service_account_email = output.browser_service_account_email
      bucket_name                   = output.bucket_name
      cluster_name                  = output.cluster_name
      database_host                 = output.database_host
      database_max_connections      = output.database_max_connections
      database_name                 = output.database_name
      database_username             = output.database_username
      enable_factory_bucket         = output.enable_factory_bucket
      enable_tailscale              = output.enable_tailscale
      exposure                      = output.exposure
      factory_bucket                = output.factory_bucket
      factory_bucket_endpoint       = output.factory_bucket_endpoint
      factory_bucket_region         = output.factory_bucket_region
      factory_service_account_email = output.factory_service_account_email
      factory_service_accounts      = output.factory_service_accounts
      flyte_config                  = output.flyte_config
      flyte_url                     = output.flyte_url
      kubeconfig_command            = output.kubeconfig_command
      node_service_account_email    = output.node_service_account_email
      oauth                         = output.oauth
      oauth_callback_url            = output.oauth_callback_url
      oauth_client_id               = output.oauth_client_id
      oauth_enabled                 = output.oauth_enabled
      oauth_issuer_url              = output.oauth_issuer_url
      project_id                    = output.project_id
      public                        = output.public
      region                        = output.region
      sandbox_runtimes              = output.sandbox_runtimes
      service_accounts              = output.service_accounts
      tailnet_domain                = output.tailnet_domain
      tailscale                     = output.tailscale
      task_service_account_email    = output.task_service_account_email
    }) == jsonencode({ for k, v in jsondecode(file("../helm/tests/fixtures/public.json")) : k => v if !contains(["cluster_ca_certificate", "cluster_endpoint", "database_password"], k) })
    error_message = "infra's outputs for the public scenario differ from helm/tests/fixtures/public.json, which the helm tests plan against"
  }

  assert {
    condition = jsonencode({
      cluster_ca_certificate = output.cluster_ca_certificate
      cluster_endpoint       = output.cluster_endpoint
      database_password      = output.database_password
    }) == jsonencode({ for k, v in jsondecode(file("../helm/tests/fixtures/public.json")) : k => v if contains(["cluster_ca_certificate", "cluster_endpoint", "database_password"], k) })
    error_message = "infra's sensitive outputs for the public scenario differ from helm/tests/fixtures/public.json"
  }
}

# The inputs of the "tailscale" scenario, against ../helm/tests/fixtures/tailscale.json.
run "tailscale" {
  command = plan

  variables {
    name                       = "test-flyte"
    project_id                 = "example-project"
    region                     = "example-region1"
    master_authorized_networks = [{ cidr_block = "203.0.113.0/24", display_name = "office" }]
    exposure                   = "tailscale"
    enable_tailscale           = true
    tailscale                  = { tailnet = "example-tailnet", oauth_client_id = "example-client-id" }
  }

  # The values this root cannot know at plan, from the fixture itself; everything else is computed by this root.
  override_module {
    target = module.gke
    outputs = {
      ca_certificate     = jsondecode(file("../helm/tests/fixtures/tailscale.json")).cluster_ca_certificate
      endpoint           = jsondecode(file("../helm/tests/fixtures/tailscale.json")).cluster_endpoint
      identity_namespace = "example-project.svc.id.goog"
      name               = jsondecode(file("../helm/tests/fixtures/tailscale.json")).cluster_name
      service_account    = jsondecode(file("../helm/tests/fixtures/tailscale.json")).node_service_account_email
    }
  }

  override_resource {
    target          = random_password.database
    override_during = plan
    values          = { result = jsondecode(file("../helm/tests/fixtures/tailscale.json")).database_password }
  }

  override_resource {
    target          = google_sql_database_instance.this
    override_during = plan
    values          = { private_ip_address = jsondecode(file("../helm/tests/fixtures/tailscale.json")).database_host }
  }

  override_resource {
    target          = google_service_account.workload["backend"]
    override_during = plan
    values = {
      email = jsondecode(file("../helm/tests/fixtures/tailscale.json")).backend_service_account_email
      name  = "projects/example-project/serviceAccounts/${jsondecode(file("../helm/tests/fixtures/tailscale.json")).backend_service_account_email}"
    }
  }

  override_resource {
    target          = google_service_account.workload["task"]
    override_during = plan
    values = {
      email = jsondecode(file("../helm/tests/fixtures/tailscale.json")).task_service_account_email
      name  = "projects/example-project/serviceAccounts/${jsondecode(file("../helm/tests/fixtures/tailscale.json")).task_service_account_email}"
    }
  }

  # jsonencode on both sides, because == finds a list and a tuple with the same elements different. Every output in
  # one object, so a failure shows the difference and a fixture key no output covers fails the run; the sensitive
  # ones on their own, since one sensitive value would hide the whole difference.
  assert {
    condition = jsonencode({
      backend_service_account_email = output.backend_service_account_email
      browser_service_account_email = output.browser_service_account_email
      bucket_name                   = output.bucket_name
      cluster_name                  = output.cluster_name
      database_host                 = output.database_host
      database_max_connections      = output.database_max_connections
      database_name                 = output.database_name
      database_username             = output.database_username
      enable_factory_bucket         = output.enable_factory_bucket
      enable_tailscale              = output.enable_tailscale
      exposure                      = output.exposure
      factory_bucket                = output.factory_bucket
      factory_bucket_endpoint       = output.factory_bucket_endpoint
      factory_bucket_region         = output.factory_bucket_region
      factory_service_account_email = output.factory_service_account_email
      factory_service_accounts      = output.factory_service_accounts
      flyte_config                  = output.flyte_config
      flyte_url                     = output.flyte_url
      kubeconfig_command            = output.kubeconfig_command
      node_service_account_email    = output.node_service_account_email
      oauth                         = output.oauth
      oauth_callback_url            = output.oauth_callback_url
      oauth_client_id               = output.oauth_client_id
      oauth_enabled                 = output.oauth_enabled
      oauth_issuer_url              = output.oauth_issuer_url
      project_id                    = output.project_id
      public                        = output.public
      region                        = output.region
      sandbox_runtimes              = output.sandbox_runtimes
      service_accounts              = output.service_accounts
      tailnet_domain                = output.tailnet_domain
      tailscale                     = output.tailscale
      task_service_account_email    = output.task_service_account_email
    }) == jsonencode({ for k, v in jsondecode(file("../helm/tests/fixtures/tailscale.json")) : k => v if !contains(["cluster_ca_certificate", "cluster_endpoint", "database_password"], k) })
    error_message = "infra's outputs for the tailscale scenario differ from helm/tests/fixtures/tailscale.json, which the helm tests plan against"
  }

  assert {
    condition = jsonencode({
      cluster_ca_certificate = output.cluster_ca_certificate
      cluster_endpoint       = output.cluster_endpoint
      database_password      = output.database_password
    }) == jsonencode({ for k, v in jsondecode(file("../helm/tests/fixtures/tailscale.json")) : k => v if contains(["cluster_ca_certificate", "cluster_endpoint", "database_password"], k) })
    error_message = "infra's sensitive outputs for the tailscale scenario differ from helm/tests/fixtures/tailscale.json"
  }
}

# The inputs of the "tailscale-oauth" scenario, against ../helm/tests/fixtures/tailscale-oauth.json.
run "tailscale-oauth" {
  command = plan

  variables {
    name                       = "test-flyte"
    project_id                 = "example-project"
    region                     = "example-region1"
    master_authorized_networks = [{ cidr_block = "203.0.113.0/24", display_name = "office" }]
    exposure                   = "tailscale"
    enable_tailscale           = true
    tailscale                  = { tailnet = "example-tailnet", oauth_client_id = "example-client-id" }
    enable_oauth               = true
    oauth                      = { allowed_email_domains = ["example.com"] }
    oauth_client_id            = "example-client-id.apps.googleusercontent.com"
  }

  # The values this root cannot know at plan, from the fixture itself; everything else is computed by this root.
  override_module {
    target = module.gke
    outputs = {
      ca_certificate     = jsondecode(file("../helm/tests/fixtures/tailscale-oauth.json")).cluster_ca_certificate
      endpoint           = jsondecode(file("../helm/tests/fixtures/tailscale-oauth.json")).cluster_endpoint
      identity_namespace = "example-project.svc.id.goog"
      name               = jsondecode(file("../helm/tests/fixtures/tailscale-oauth.json")).cluster_name
      service_account    = jsondecode(file("../helm/tests/fixtures/tailscale-oauth.json")).node_service_account_email
    }
  }

  override_resource {
    target          = random_password.database
    override_during = plan
    values          = { result = jsondecode(file("../helm/tests/fixtures/tailscale-oauth.json")).database_password }
  }

  override_resource {
    target          = google_sql_database_instance.this
    override_during = plan
    values          = { private_ip_address = jsondecode(file("../helm/tests/fixtures/tailscale-oauth.json")).database_host }
  }

  override_resource {
    target          = google_service_account.workload["backend"]
    override_during = plan
    values = {
      email = jsondecode(file("../helm/tests/fixtures/tailscale-oauth.json")).backend_service_account_email
      name  = "projects/example-project/serviceAccounts/${jsondecode(file("../helm/tests/fixtures/tailscale-oauth.json")).backend_service_account_email}"
    }
  }

  override_resource {
    target          = google_service_account.workload["task"]
    override_during = plan
    values = {
      email = jsondecode(file("../helm/tests/fixtures/tailscale-oauth.json")).task_service_account_email
      name  = "projects/example-project/serviceAccounts/${jsondecode(file("../helm/tests/fixtures/tailscale-oauth.json")).task_service_account_email}"
    }
  }

  # jsonencode on both sides, because == finds a list and a tuple with the same elements different. Every output in
  # one object, so a failure shows the difference and a fixture key no output covers fails the run; the sensitive
  # ones on their own, since one sensitive value would hide the whole difference.
  assert {
    condition = jsonencode({
      backend_service_account_email = output.backend_service_account_email
      browser_service_account_email = output.browser_service_account_email
      bucket_name                   = output.bucket_name
      cluster_name                  = output.cluster_name
      database_host                 = output.database_host
      database_max_connections      = output.database_max_connections
      database_name                 = output.database_name
      database_username             = output.database_username
      enable_factory_bucket         = output.enable_factory_bucket
      enable_tailscale              = output.enable_tailscale
      exposure                      = output.exposure
      factory_bucket                = output.factory_bucket
      factory_bucket_endpoint       = output.factory_bucket_endpoint
      factory_bucket_region         = output.factory_bucket_region
      factory_service_account_email = output.factory_service_account_email
      factory_service_accounts      = output.factory_service_accounts
      flyte_config                  = output.flyte_config
      flyte_url                     = output.flyte_url
      kubeconfig_command            = output.kubeconfig_command
      node_service_account_email    = output.node_service_account_email
      oauth                         = output.oauth
      oauth_callback_url            = output.oauth_callback_url
      oauth_client_id               = output.oauth_client_id
      oauth_enabled                 = output.oauth_enabled
      oauth_issuer_url              = output.oauth_issuer_url
      project_id                    = output.project_id
      public                        = output.public
      region                        = output.region
      sandbox_runtimes              = output.sandbox_runtimes
      service_accounts              = output.service_accounts
      tailnet_domain                = output.tailnet_domain
      tailscale                     = output.tailscale
      task_service_account_email    = output.task_service_account_email
    }) == jsonencode({ for k, v in jsondecode(file("../helm/tests/fixtures/tailscale-oauth.json")) : k => v if !contains(["cluster_ca_certificate", "cluster_endpoint", "database_password"], k) })
    error_message = "infra's outputs for the tailscale-oauth scenario differ from helm/tests/fixtures/tailscale-oauth.json, which the helm tests plan against"
  }

  assert {
    condition = jsonencode({
      cluster_ca_certificate = output.cluster_ca_certificate
      cluster_endpoint       = output.cluster_endpoint
      database_password      = output.database_password
    }) == jsonencode({ for k, v in jsondecode(file("../helm/tests/fixtures/tailscale-oauth.json")) : k => v if contains(["cluster_ca_certificate", "cluster_endpoint", "database_password"], k) })
    error_message = "infra's sensitive outputs for the tailscale-oauth scenario differ from helm/tests/fixtures/tailscale-oauth.json"
  }
}

# The inputs of the "spot" scenario, against ../helm/tests/fixtures/spot.json.
run "spot" {
  command = plan

  variables {
    name                       = "test-flyte"
    project_id                 = "example-project"
    region                     = "example-region1"
    master_authorized_networks = [{ cidr_block = "203.0.113.0/24", display_name = "office" }]
    exposure                   = "tailscale"
    enable_tailscale           = true
    tailscale                  = { tailnet = "example-tailnet", oauth_client_id = "example-client-id" }
    system_node_pool           = { spot = true }
    worker_node_pool           = { enabled = true, spot = true }
    gpu_node_pool              = { enabled = true, spot = true }
    enable_factory_bucket      = true
    database                   = { tier = "db-f1-micro", disk_size_gb = 10 }
  }

  # The values this root cannot know at plan, from the fixture itself; everything else is computed by this root.
  override_module {
    target = module.gke
    outputs = {
      ca_certificate     = jsondecode(file("../helm/tests/fixtures/spot.json")).cluster_ca_certificate
      endpoint           = jsondecode(file("../helm/tests/fixtures/spot.json")).cluster_endpoint
      identity_namespace = "example-project.svc.id.goog"
      name               = jsondecode(file("../helm/tests/fixtures/spot.json")).cluster_name
      service_account    = jsondecode(file("../helm/tests/fixtures/spot.json")).node_service_account_email
    }
  }

  override_resource {
    target          = random_password.database
    override_during = plan
    values          = { result = jsondecode(file("../helm/tests/fixtures/spot.json")).database_password }
  }

  override_resource {
    target          = google_sql_database_instance.this
    override_during = plan
    values          = { private_ip_address = jsondecode(file("../helm/tests/fixtures/spot.json")).database_host }
  }

  override_resource {
    target          = google_service_account.workload["backend"]
    override_during = plan
    values = {
      email = jsondecode(file("../helm/tests/fixtures/spot.json")).backend_service_account_email
      name  = "projects/example-project/serviceAccounts/${jsondecode(file("../helm/tests/fixtures/spot.json")).backend_service_account_email}"
    }
  }

  override_resource {
    target          = google_service_account.workload["task"]
    override_during = plan
    values = {
      email = jsondecode(file("../helm/tests/fixtures/spot.json")).task_service_account_email
      name  = "projects/example-project/serviceAccounts/${jsondecode(file("../helm/tests/fixtures/spot.json")).task_service_account_email}"
    }
  }

  override_resource {
    target          = google_service_account.factory["factory"]
    override_during = plan
    values = {
      email = jsondecode(file("../helm/tests/fixtures/spot.json")).factory_service_account_email
      name  = "projects/example-project/serviceAccounts/${jsondecode(file("../helm/tests/fixtures/spot.json")).factory_service_account_email}"
    }
  }

  override_resource {
    target          = google_service_account.factory["browser"]
    override_during = plan
    values = {
      email = jsondecode(file("../helm/tests/fixtures/spot.json")).browser_service_account_email
      name  = "projects/example-project/serviceAccounts/${jsondecode(file("../helm/tests/fixtures/spot.json")).browser_service_account_email}"
    }
  }

  override_resource {
    target          = google_project_iam_custom_role.factory_list
    override_during = plan
    values          = { id = "projects/example-project/roles/example_factory_list" }
  }

  # jsonencode on both sides, because == finds a list and a tuple with the same elements different. Every output in
  # one object, so a failure shows the difference and a fixture key no output covers fails the run; the sensitive
  # ones on their own, since one sensitive value would hide the whole difference.
  assert {
    condition = jsonencode({
      backend_service_account_email = output.backend_service_account_email
      browser_service_account_email = output.browser_service_account_email
      bucket_name                   = output.bucket_name
      cluster_name                  = output.cluster_name
      database_host                 = output.database_host
      database_max_connections      = output.database_max_connections
      database_name                 = output.database_name
      database_username             = output.database_username
      enable_factory_bucket         = output.enable_factory_bucket
      enable_tailscale              = output.enable_tailscale
      exposure                      = output.exposure
      factory_bucket                = output.factory_bucket
      factory_bucket_endpoint       = output.factory_bucket_endpoint
      factory_bucket_region         = output.factory_bucket_region
      factory_service_account_email = output.factory_service_account_email
      factory_service_accounts      = output.factory_service_accounts
      flyte_config                  = output.flyte_config
      flyte_url                     = output.flyte_url
      kubeconfig_command            = output.kubeconfig_command
      node_service_account_email    = output.node_service_account_email
      oauth                         = output.oauth
      oauth_callback_url            = output.oauth_callback_url
      oauth_client_id               = output.oauth_client_id
      oauth_enabled                 = output.oauth_enabled
      oauth_issuer_url              = output.oauth_issuer_url
      project_id                    = output.project_id
      public                        = output.public
      region                        = output.region
      sandbox_runtimes              = output.sandbox_runtimes
      service_accounts              = output.service_accounts
      tailnet_domain                = output.tailnet_domain
      tailscale                     = output.tailscale
      task_service_account_email    = output.task_service_account_email
    }) == jsonencode({ for k, v in jsondecode(file("../helm/tests/fixtures/spot.json")) : k => v if !contains(["cluster_ca_certificate", "cluster_endpoint", "database_password"], k) })
    error_message = "infra's outputs for the spot scenario differ from helm/tests/fixtures/spot.json, which the helm tests plan against"
  }

  assert {
    condition = jsonencode({
      cluster_ca_certificate = output.cluster_ca_certificate
      cluster_endpoint       = output.cluster_endpoint
      database_password      = output.database_password
    }) == jsonencode({ for k, v in jsondecode(file("../helm/tests/fixtures/spot.json")) : k => v if contains(["cluster_ca_certificate", "cluster_endpoint", "database_password"], k) })
    error_message = "infra's sensitive outputs for the spot scenario differ from helm/tests/fixtures/spot.json"
  }
}

# The inputs of the "factory" scenario, against ../helm/tests/fixtures/factory.json.
run "factory" {
  command = plan

  variables {
    name                       = "test-flyte"
    project_id                 = "example-project"
    region                     = "example-region1"
    master_authorized_networks = [{ cidr_block = "203.0.113.0/24", display_name = "office" }]
    exposure                   = "tailscale"
    enable_tailscale           = true
    tailscale                  = { tailnet = "example-tailnet", oauth_client_id = "example-client-id" }
    system_node_pool           = { spot = true }
    worker_node_pool           = { enabled = true, spot = true }
    gpu_node_pool              = { enabled = true, spot = true }
    enable_factory_bucket      = true
    database                   = { tier = "db-f1-micro", disk_size_gb = 10 }
    gvisor_node_pool           = { enabled = true }
    microvm_node_pool          = { enabled = true }
  }

  # The values this root cannot know at plan, from the fixture itself; everything else is computed by this root.
  override_module {
    target = module.gke
    outputs = {
      ca_certificate     = jsondecode(file("../helm/tests/fixtures/factory.json")).cluster_ca_certificate
      endpoint           = jsondecode(file("../helm/tests/fixtures/factory.json")).cluster_endpoint
      identity_namespace = "example-project.svc.id.goog"
      name               = jsondecode(file("../helm/tests/fixtures/factory.json")).cluster_name
      service_account    = jsondecode(file("../helm/tests/fixtures/factory.json")).node_service_account_email
    }
  }

  override_resource {
    target          = random_password.database
    override_during = plan
    values          = { result = jsondecode(file("../helm/tests/fixtures/factory.json")).database_password }
  }

  override_resource {
    target          = google_sql_database_instance.this
    override_during = plan
    values          = { private_ip_address = jsondecode(file("../helm/tests/fixtures/factory.json")).database_host }
  }

  override_resource {
    target          = google_service_account.workload["backend"]
    override_during = plan
    values = {
      email = jsondecode(file("../helm/tests/fixtures/factory.json")).backend_service_account_email
      name  = "projects/example-project/serviceAccounts/${jsondecode(file("../helm/tests/fixtures/factory.json")).backend_service_account_email}"
    }
  }

  override_resource {
    target          = google_service_account.workload["task"]
    override_during = plan
    values = {
      email = jsondecode(file("../helm/tests/fixtures/factory.json")).task_service_account_email
      name  = "projects/example-project/serviceAccounts/${jsondecode(file("../helm/tests/fixtures/factory.json")).task_service_account_email}"
    }
  }

  override_resource {
    target          = google_service_account.factory["factory"]
    override_during = plan
    values = {
      email = jsondecode(file("../helm/tests/fixtures/factory.json")).factory_service_account_email
      name  = "projects/example-project/serviceAccounts/${jsondecode(file("../helm/tests/fixtures/factory.json")).factory_service_account_email}"
    }
  }

  override_resource {
    target          = google_service_account.factory["browser"]
    override_during = plan
    values = {
      email = jsondecode(file("../helm/tests/fixtures/factory.json")).browser_service_account_email
      name  = "projects/example-project/serviceAccounts/${jsondecode(file("../helm/tests/fixtures/factory.json")).browser_service_account_email}"
    }
  }

  override_resource {
    target          = google_project_iam_custom_role.factory_list
    override_during = plan
    values          = { id = "projects/example-project/roles/example_factory_list" }
  }

  # jsonencode on both sides, because == finds a list and a tuple with the same elements different. Every output in
  # one object, so a failure shows the difference and a fixture key no output covers fails the run; the sensitive
  # ones on their own, since one sensitive value would hide the whole difference.
  assert {
    condition = jsonencode({
      backend_service_account_email = output.backend_service_account_email
      browser_service_account_email = output.browser_service_account_email
      bucket_name                   = output.bucket_name
      cluster_name                  = output.cluster_name
      database_host                 = output.database_host
      database_max_connections      = output.database_max_connections
      database_name                 = output.database_name
      database_username             = output.database_username
      enable_factory_bucket         = output.enable_factory_bucket
      enable_tailscale              = output.enable_tailscale
      exposure                      = output.exposure
      factory_bucket                = output.factory_bucket
      factory_bucket_endpoint       = output.factory_bucket_endpoint
      factory_bucket_region         = output.factory_bucket_region
      factory_service_account_email = output.factory_service_account_email
      factory_service_accounts      = output.factory_service_accounts
      flyte_config                  = output.flyte_config
      flyte_url                     = output.flyte_url
      kubeconfig_command            = output.kubeconfig_command
      node_service_account_email    = output.node_service_account_email
      oauth                         = output.oauth
      oauth_callback_url            = output.oauth_callback_url
      oauth_client_id               = output.oauth_client_id
      oauth_enabled                 = output.oauth_enabled
      oauth_issuer_url              = output.oauth_issuer_url
      project_id                    = output.project_id
      public                        = output.public
      region                        = output.region
      sandbox_runtimes              = output.sandbox_runtimes
      service_accounts              = output.service_accounts
      tailnet_domain                = output.tailnet_domain
      tailscale                     = output.tailscale
      task_service_account_email    = output.task_service_account_email
    }) == jsonencode({ for k, v in jsondecode(file("../helm/tests/fixtures/factory.json")) : k => v if !contains(["cluster_ca_certificate", "cluster_endpoint", "database_password"], k) })
    error_message = "infra's outputs for the factory scenario differ from helm/tests/fixtures/factory.json, which the helm tests plan against"
  }

  assert {
    condition = jsonencode({
      cluster_ca_certificate = output.cluster_ca_certificate
      cluster_endpoint       = output.cluster_endpoint
      database_password      = output.database_password
    }) == jsonencode({ for k, v in jsondecode(file("../helm/tests/fixtures/factory.json")) : k => v if contains(["cluster_ca_certificate", "cluster_endpoint", "database_password"], k) })
    error_message = "infra's sensitive outputs for the factory scenario differ from helm/tests/fixtures/factory.json"
  }
}
