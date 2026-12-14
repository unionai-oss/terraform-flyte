# The agent factory's state bucket (factory_bucket.tf): absent by default, and when it is on, versioned, private and
# open to the factory's two service accounts alone (the GCP section of flyte-agent-factory's docs/terraform-factory-bucket.md).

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

# Computed values the assertions need at plan time: the Google service accounts' emails (one value for every instance)
# and the custom role's ID.
override_resource {
  target          = google_service_account.workload
  override_during = plan
  values = {
    email = "test-flyte-sa@example-project.iam.gserviceaccount.com"
    name  = "projects/example-project/serviceAccounts/test-flyte-sa@example-project.iam.gserviceaccount.com"
  }
}

override_resource {
  target          = google_service_account.factory
  override_during = plan
  values = {
    email = "test-factory-sa@example-project.iam.gserviceaccount.com"
    name  = "projects/example-project/serviceAccounts/test-factory-sa@example-project.iam.gserviceaccount.com"
  }
}

override_resource {
  target          = google_project_iam_custom_role.factory_list
  override_during = plan
  values          = { id = "projects/test-project/roles/test_flyte_factory_list_abcd1234" }
}

override_resource {
  target          = google_sql_database_instance.this
  override_during = plan
  values          = { private_ip_address = "10.20.0.3" }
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
    condition = (
      length(google_storage_bucket.factory) == 0 &&
      length(google_service_account.factory) == 0 &&
      length(google_service_account_iam_member.factory_workload_identity) == 0 &&
      length(google_storage_bucket_iam_member.factory) == 0 &&
      length(google_storage_bucket_iam_member.browser) == 0 &&
      length(google_storage_bucket_iam_member.list) == 0 &&
      length(google_project_iam_custom_role.factory_list) == 0
    )
    error_message = "nothing of the factory bucket exists unless enable_factory_bucket is true"
  }

  assert {
    condition = (
      !output.enable_factory_bucket &&
      output.factory_bucket == null &&
      output.factory_bucket_region == null &&
      output.factory_bucket_endpoint == null &&
      output.factory_service_account_email == null &&
      output.browser_service_account_email == null &&
      output.factory_service_accounts == null
    )
    error_message = "the factory outputs are null (so absent from state) when the bucket is off"
  }
}

run "on" {
  command = plan

  variables {
    enable_factory_bucket = true
  }

  assert {
    condition = (
      google_storage_bucket.factory[0].name == "test-flyte-factory-abcd1234" &&
      google_storage_bucket.factory[0].location == "example-region1" &&
      google_storage_bucket.factory[0].uniform_bucket_level_access &&
      google_storage_bucket.factory[0].public_access_prevention == "enforced" &&
      google_storage_bucket.factory[0].labels == tomap({ "managed-by" = "terraform", "stack" = "test-flyte" })
    )
    error_message = "the bucket is <name>-factory-<suffix>, private, with uniform access and the labels"
  }

  assert {
    condition     = google_storage_bucket.factory[0].versioning[0].enabled && length(google_storage_bucket.factory[0].encryption) == 0
    error_message = "versioned, with Google-managed keys by default"
  }

  assert {
    condition = (
      length(google_storage_bucket.factory[0].lifecycle_rule) == 2 &&
      one(google_storage_bucket.factory[0].lifecycle_rule[0].condition).days_since_noncurrent_time == 30 &&
      one(google_storage_bucket.factory[0].lifecycle_rule[1].condition).age == 30 &&
      jsonencode(one(google_storage_bucket.factory[0].lifecycle_rule[1].condition).matches_prefix) == jsonencode(["audit/"])
    )
    error_message = "old versions and audit/ records expire after 30 days"
  }

  assert {
    condition = (
      google_service_account.factory["factory"].account_id == "test-flyte-factory" &&
      google_service_account.factory["browser"].account_id == "test-flyte-browser"
    )
    error_message = "one Google service account each for the factory and the browser app"
  }

  assert {
    condition = (
      google_service_account_iam_member.factory_workload_identity["factory"].member == "serviceAccount:example-project.svc.id.goog[flyte/flyte-factory]" &&
      google_service_account_iam_member.factory_workload_identity["browser"].member == "serviceAccount:example-project.svc.id.goog[flyte/factory-browser]" &&
      google_service_account_iam_member.factory_workload_identity["factory"].role == "roles/iam.workloadIdentityUser"
    )
    error_message = "Workload Identity binds each to exactly its own Kubernetes service account"
  }

  assert {
    condition = (
      toset(keys(google_storage_bucket_iam_member.factory)) == toset(["state/", "audit/"]) &&
      alltrue([for k, m in google_storage_bucket_iam_member.factory : (
        m.role == "roles/storage.objectAdmin" &&
        m.bucket == "test-flyte-factory-abcd1234" &&
        m.member == "serviceAccount:test-factory-sa@example-project.iam.gserviceaccount.com" &&
        m.condition[0].expression == "resource.name.startsWith(\"projects/_/buckets/test-flyte-factory-abcd1234/objects/${k}\")"
      )])
    )
    error_message = "the factory reads, writes and deletes under state/ and audit/ only"
  }

  assert {
    condition = (
      google_storage_bucket_iam_member.browser[0].role == "roles/storage.objectUser" &&
      google_storage_bucket_iam_member.browser[0].condition[0].expression == "resource.name.startsWith(\"projects/_/buckets/test-flyte-factory-abcd1234/objects/browser/\")"
    )
    error_message = "the browser app reads and writes under browser/ only"
  }

  assert {
    condition = (
      google_project_iam_custom_role.factory_list[0].role_id == "test_flyte_factory_list_abcd1234" &&
      google_project_iam_custom_role.factory_list[0].permissions == toset(["storage.objects.list"]) &&
      toset(keys(google_storage_bucket_iam_member.list)) == toset(["factory", "browser"])
    )
    error_message = "listing is its own grant: a custom role with one permission, for both accounts"
  }

  assert {
    condition     = alltrue([for m in concat(values(google_storage_bucket_iam_member.factory), google_storage_bucket_iam_member.browser, values(google_storage_bucket_iam_member.list)) : m.role != "roles/storage.legacyBucketReader"])
    error_message = "legacyBucketReader lists every object name, so the list grant is the only one that does"
  }

  assert {
    condition     = alltrue([for m in concat(values(google_storage_bucket_iam_member.backend), values(google_storage_bucket_iam_member.task)) : m.bucket == google_storage_bucket.this.name])
    error_message = "Flyte's backend and task accounts are granted on Flyte's own bucket only, never on the factory's"
  }

  assert {
    condition     = google_storage_bucket_iam_member.browser[0].condition[0].expression == "resource.name.startsWith(\"projects/_/buckets/test-flyte-factory-abcd1234/objects/browser/\")"
    error_message = "the browser binding's condition is the object-name prefix of browser/ in the factory bucket"
  }

  assert {
    condition = (
      output.enable_factory_bucket &&
      output.factory_bucket == "gs://test-flyte-factory-abcd1234" &&
      output.factory_bucket_region == "example-region1" &&
      output.factory_bucket_endpoint == "" &&
      output.factory_service_account_email == "test-factory-sa@example-project.iam.gserviceaccount.com" &&
      output.browser_service_account_email == output.factory_service_account_email
    )
    error_message = "the bucket URI has no path prefix, GCS has no endpoint, and the service accounts are output"
  }

  assert {
    condition     = jsonencode(output.factory_service_accounts) == jsonencode({ browser = { name = "factory-browser", namespace = "flyte" }, factory = { name = "flyte-factory", namespace = "flyte" } })
    error_message = "the helm root creates the two Kubernetes service accounts under these names"
  }
}

run "settings_are_passed_through" {
  command = plan

  variables {
    enable_factory_bucket = true
    factory_bucket = {
      name                    = "example-factory-state"
      noncurrent_days         = 7
      audit_days              = 14
      kms_key_name            = "projects/example-project/locations/example-region1/keyRings/example/cryptoKeys/example"
      factory_service_account = "my-factory"
      browser_service_account = "my-browser"
    }
  }

  assert {
    condition     = output.factory_bucket == "gs://example-factory-state"
    error_message = "factory_bucket.name replaces the derived name"
  }

  assert {
    condition     = one(google_storage_bucket.factory[0].encryption).default_kms_key_name == "projects/example-project/locations/example-region1/keyRings/example/cryptoKeys/example"
    error_message = "the CMEK key reaches the bucket"
  }

  assert {
    condition = (
      one(google_storage_bucket.factory[0].lifecycle_rule[0].condition).days_since_noncurrent_time == 7 &&
      one(google_storage_bucket.factory[0].lifecycle_rule[1].condition).age == 14
    )
    error_message = "the retention days reach the lifecycle rules"
  }

  assert {
    condition     = jsonencode(output.factory_service_accounts) == jsonencode({ browser = { name = "my-browser", namespace = "flyte" }, factory = { name = "my-factory", namespace = "flyte" } })
    error_message = "the Kubernetes service account names are configurable"
  }
}

run "rejects_factory_account_named_like_a_flyte_account" {
  command = plan

  variables {
    enable_factory_bucket = true
    factory_bucket        = { factory_service_account = "flyte-task" }
  }

  expect_failures = [var.factory_bucket]
}

run "rejects_browser_account_named_like_the_factory_account" {
  command = plan

  variables {
    enable_factory_bucket = true
    factory_bucket        = { browser_service_account = "flyte-factory" }
  }

  expect_failures = [var.factory_bucket]
}

# The factory bucket holds the agent factory's state: the data retention rule must never reach it, or a delete after
# data_retention_days would remove live state objects. Only its own noncurrent-version and audit/ rules may exist. A
# noncurrent rule is recognised by days_since_noncurrent_time, not with_state: the mock provider leaves with_state
# unknown on the audit/ rule.
run "factory_bucket_has_no_data_retention_rule" {
  command = plan

  variables {
    enable_factory_bucket = true
  }

  assert {
    condition = (
      length(google_storage_bucket.factory[0].lifecycle_rule) == 2 &&
      alltrue([
        for r in google_storage_bucket.factory[0].lifecycle_rule :
        one(r.condition).matches_prefix != null ? jsonencode(one(r.condition).matches_prefix) == jsonencode(["audit/"]) : (one(r.condition).days_since_noncurrent_time != null && one(r.condition).age == null)
      ])
    )
    error_message = "every rule on the factory bucket is for noncurrent versions or audit/, never an age-based delete of live objects"
  }

  # The other half: the Flyte data bucket keeps its retention rule when the factory bucket is on.
  assert {
    condition = (
      length(google_storage_bucket.this.lifecycle_rule) == 1 &&
      one(one(google_storage_bucket.this.lifecycle_rule).action).type == "Delete" &&
      one(one(google_storage_bucket.this.lifecycle_rule).condition).age == 30 &&
      alltrue([
        for r in google_storage_bucket.this.lifecycle_rule :
        [for k, v in one(r.condition) : k if k != "with_state" && v != null] == ["age"]
      ])
    )
    error_message = "with the factory bucket on, the Flyte data bucket still has exactly one rule: delete at 30 days, whole bucket"
  }
}

run "factory_bucket_has_no_data_retention_rule_with_other_retention" {
  command = plan

  variables {
    enable_factory_bucket  = true
    data_retention_days    = 7
    data_cold_storage_days = 3
  }

  assert {
    condition = (
      length(google_storage_bucket.factory[0].lifecycle_rule) == 2 &&
      alltrue([
        for r in google_storage_bucket.factory[0].lifecycle_rule :
        one(r.condition).matches_prefix != null ? jsonencode(one(r.condition).matches_prefix) == jsonencode(["audit/"]) : (one(r.condition).days_since_noncurrent_time != null && one(r.condition).age == null)
      ]) &&
      alltrue([for r in google_storage_bucket.factory[0].lifecycle_rule : one(r.action).type == "Delete"])
    )
    error_message = "a non-default data_retention_days or cold storage setting adds nothing to the factory bucket"
  }

  # The other half: the Flyte data bucket gets both of its rules when the factory bucket is on.
  assert {
    condition = (
      length(google_storage_bucket.this.lifecycle_rule) == 2 &&
      one(one([for r in google_storage_bucket.this.lifecycle_rule : r if one(r.action).type == "Delete"]).condition).age == 7 &&
      one(one([for r in google_storage_bucket.this.lifecycle_rule : r if one(r.action).type == "SetStorageClass"]).condition).age == 3 &&
      one(one([for r in google_storage_bucket.this.lifecycle_rule : r if one(r.action).type == "SetStorageClass"]).action).storage_class == "NEARLINE" &&
      alltrue([
        for r in google_storage_bucket.this.lifecycle_rule :
        [for k, v in one(r.condition) : k if k != "with_state" && v != null] == ["age"]
      ])
    )
    error_message = "with the factory bucket on, the Flyte data bucket has delete at 7 days and NEARLINE at 3 days, whole bucket"
  }
}
