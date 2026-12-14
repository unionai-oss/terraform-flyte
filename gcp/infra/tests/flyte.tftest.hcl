# Flyte layer (flyte.tf): storage, database and workload identity, and the outputs the helm root reads for them, and the
# name validation that the derived names depend on.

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

# Computed values the assertions need at plan time: the Google service accounts' emails and the database's private IP.
override_resource {
  target          = google_service_account.workload
  override_during = plan
  values = {
    email = "test-flyte-sa@example-project.iam.gserviceaccount.com"
    name  = "projects/example-project/serviceAccounts/test-flyte-sa@example-project.iam.gserviceaccount.com"
  }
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

run "flyte_layer_with_default_inputs" {
  command = plan

  assert {
    condition     = google_storage_bucket.this.name == "test-flyte-abcd1234" && output.bucket_name == "test-flyte-abcd1234"
    error_message = "the bucket is <name>-<suffix>"
  }

  assert {
    condition = (
      google_storage_bucket.this.location == "example-region1" &&
      google_storage_bucket.this.uniform_bucket_level_access &&
      google_storage_bucket.this.public_access_prevention == "enforced" &&
      google_storage_bucket.this.labels == tomap({ "managed-by" = "terraform", "stack" = "test-flyte" })
    )
    error_message = "the bucket is in the region, never public, with uniform access and the labels"
  }

  assert {
    condition     = google_storage_bucket.this.force_destroy != true
    error_message = "a bucket that holds objects must block destroy, not be emptied by it"
  }

  assert {
    condition     = toset(keys(google_project_service.product_apis)) == toset(["servicenetworking.googleapis.com", "sqladmin.googleapis.com"])
    error_message = "the product layer enables the two APIs the base does not"
  }

  assert {
    condition     = jsonencode(output.service_accounts) == jsonencode({ backend = { name = "flyte-backend", namespace = "flyte" }, task = { name = "flyte-task", namespace = "flyte" } })
    error_message = "the helm root creates the Kubernetes service accounts under the names the bindings trust"
  }

  assert {
    condition = (
      google_service_account.workload["backend"].account_id == "test-flyte-backend" &&
      google_service_account.workload["task"].account_id == "test-flyte-task"
    )
    error_message = "one Google service account each for the backend and the task pods"
  }

  assert {
    condition = (
      google_service_account_iam_member.workload_identity["backend"].role == "roles/iam.workloadIdentityUser" &&
      google_service_account_iam_member.workload_identity["backend"].member == "serviceAccount:example-project.svc.id.goog[flyte/flyte-backend]" &&
      google_service_account_iam_member.workload_identity["task"].member == "serviceAccount:example-project.svc.id.goog[flyte/flyte-task]"
    )
    error_message = "Workload Identity binds each Google service account to exactly its Kubernetes service account in the flyte namespace"
  }

  assert {
    condition = (
      toset(keys(google_storage_bucket_iam_member.backend)) == toset(["roles/storage.objectAdmin", "roles/storage.legacyBucketReader"]) &&
      toset(keys(google_storage_bucket_iam_member.task)) == toset(["roles/storage.objectUser", "roles/storage.legacyBucketReader"])
    )
    error_message = "the backend manages objects, task pods read and write them, both only on Flyte's bucket"
  }

  assert {
    condition     = google_service_account_iam_member.backend_token_creator.role == "roles/iam.serviceAccountTokenCreator"
    error_message = "the backend may sign upload URLs as itself"
  }

  assert {
    condition     = google_sql_database_instance.this.name == "test-flyte-abcd1234" && google_sql_database_instance.this.database_version == "POSTGRES_17"
    error_message = "the database is Postgres 17 named <name>-<suffix>"
  }

  assert {
    condition = (
      google_sql_database_instance.this.settings[0].ip_configuration[0].ipv4_enabled == false &&
      google_sql_database_instance.this.settings[0].ip_configuration[0].private_network == module.network.network_self_link &&
      google_sql_database_instance.this.settings[0].ip_configuration[0].ssl_mode == "ENCRYPTED_ONLY"
    )
    error_message = "Cloud SQL has no public IP, sits on the cluster's network and takes encrypted connections only"
  }

  assert {
    condition = (
      google_sql_database_instance.this.settings[0].tier == "db-custom-1-3840" &&
      google_sql_database_instance.this.settings[0].availability_type == "ZONAL" &&
      google_sql_database_instance.this.settings[0].disk_size == 10 &&
      google_sql_database_instance.this.settings[0].edition == "ENTERPRISE" &&
      google_sql_database_instance.this.settings[0].backup_configuration[0].enabled
    )
    error_message = "the default database is the smallest dedicated size, zonal, with backups"
  }

  assert {
    condition = (
      google_sql_database_instance.this.deletion_protection &&
      google_sql_database_instance.this.settings[0].deletion_protection_enabled
    )
    error_message = "the database is protected from deletion by default, like the cluster"
  }

  assert {
    condition     = google_service_networking_connection.private_services.reserved_peering_ranges == tolist([google_compute_global_address.private_services.name]) && google_compute_global_address.private_services.purpose == "VPC_PEERING"
    error_message = "the instance's private IP comes from a reserved peering range"
  }

  assert {
    condition = (
      google_sql_database.this.name == "flyte" &&
      google_sql_user.this.name == "flyte" &&
      google_sql_user.this.deletion_policy == "ABANDON" &&
      output.database_name == "flyte" &&
      output.database_username == "flyte" &&
      output.database_password == "databasepassword" &&
      output.database_host == "10.20.0.3"
    )
    error_message = "the helm root gets the connection details"
  }

  assert {
    condition     = nonsensitive(output.cluster_endpoint) == "192.0.2.1" && output.cluster_name == "test-flyte"
    error_message = "the helm root gets the cluster from the module"
  }

  assert {
    condition     = output.kubeconfig_command == "gcloud container clusters get-credentials test-flyte --region example-region1 --project test-project"
    error_message = "the kubeconfig command names the cluster, region and project"
  }

  assert {
    condition     = output.backend_service_account_email == "test-flyte-sa@example-project.iam.gserviceaccount.com" && output.task_service_account_email == output.backend_service_account_email
    error_message = "the helm root gets the Google service accounts to annotate the Kubernetes ones with"
  }
}

run "database_object_is_passed_through" {
  command = plan

  variables {
    database = { tier = "db-custom-2-7680", availability_type = "REGIONAL", disk_size_gb = 50, version = "16" }
  }

  assert {
    condition = (
      google_sql_database_instance.this.settings[0].tier == "db-custom-2-7680" &&
      google_sql_database_instance.this.settings[0].availability_type == "REGIONAL" &&
      google_sql_database_instance.this.settings[0].disk_size == 50 &&
      google_sql_database_instance.this.database_version == "POSTGRES_16"
    )
    error_message = "the database settings reach the instance"
  }
}

run "rejects_unknown_availability_type" {
  command = plan

  variables {
    database = { availability_type = "MULTI" }
  }

  expect_failures = [var.database]
}

run "deletion_protection_off_reaches_cluster_and_database" {
  command = plan

  variables {
    deletion_protection = false
  }

  assert {
    condition = (
      !google_sql_database_instance.this.deletion_protection &&
      !google_sql_database_instance.this.settings[0].deletion_protection_enabled
    )
    error_message = "one switch unprotects the database; main.tf passes the same variable to the cluster"
  }

  assert {
    condition     = can(regex("(?m)^  deletion_protection = var.deletion_protection$", one(regexall("(?s)\nmodule \"gke\" \\{\n.*?\n\\}\n", file("${path.module}/main.tf")))))
    error_message = "module.gke must take deletion_protection from var.deletion_protection"
  }
}

run "accepts_one_character_name" {
  command = plan

  variables {
    name = "a"
  }
}

run "accepts_22_character_name" {
  command = plan

  variables {
    name = "a2345678901234567890-b"
  }

  assert {
    condition     = length(var.name) == 22 && length("${var.name}-backend") <= 30
    error_message = "the longest name leaves its service account IDs within 30 characters"
  }
}

run "rejects_23_character_name" {
  command = plan

  variables {
    name = "a2345678901234567890-bc"
  }

  expect_failures = [var.name]
}

run "rejects_uppercase_name" {
  command = plan

  variables {
    name = "Bad_Name"
  }

  expect_failures = [var.name]
}

run "rejects_name_starting_with_a_digit" {
  command = plan

  variables {
    name = "1abc"
  }

  expect_failures = [var.name]
}

run "rejects_name_ending_with_a_hyphen" {
  command = plan

  variables {
    name = "abcd-"
  }

  expect_failures = [var.name]
}

# A zonal cluster lives in zones[0], not the region (main.tf); README Apply step 2 runs this command.
run "zonal_cluster_kubeconfig_names_the_zone" {
  command = plan

  variables {
    regional = false
  }

  assert {
    condition     = output.kubeconfig_command == "gcloud container clusters get-credentials test-flyte --zone zone-a --project test-project"
    error_message = "a zonal cluster's kubeconfig command names its zone; got: ${output.kubeconfig_command}"
  }
}

# Shared-core system pools: e2-medium only on the zonal cheapest path, nothing smaller anywhere (variables.tf).
run "rejects_e2_small_system_pool" {
  command = plan

  variables {
    system_node_pool = { machine_type = "e2-small" }
  }

  expect_failures = [var.system_node_pool]
}

run "rejects_e2_medium_system_pool_on_a_regional_cluster" {
  command = plan

  variables {
    system_node_pool = { machine_type = "e2-medium" }
  }

  expect_failures = [var.system_node_pool]
}

run "accepts_e2_medium_system_pool_on_a_zonal_cluster" {
  command = plan

  variables {
    regional         = false
    system_node_pool = { machine_type = "e2-medium", node_count = 1, spot = true }
  }

  assert {
    condition     = local.node_pools[0].machine_type == "e2-medium" && !local.regional
    error_message = "the zonal cheapest path's shared-core system pool reaches the node pool"
  }
}

# Data retention: the bucket deletes objects after data_retention_days (30 by default); 0 or null leaves no rule.
run "data_retention_default_deletes_after_30_days" {
  command = plan

  assert {
    condition = (
      length(google_storage_bucket.this.lifecycle_rule) == 1 &&
      one(one(google_storage_bucket.this.lifecycle_rule).action).type == "Delete" &&
      one(one(google_storage_bucket.this.lifecycle_rule).condition).age == 30
    )
    error_message = "the data bucket has exactly one rule by default: delete at 30 days, and no cold-storage rule"
  }

  # with_state is unknown at plan when unset, so it cannot be asserted absent (factory_bucket.tftest.hcl says the same).
  # Every other condition attribute is known and null when unset.
  assert {
    condition = alltrue([
      for r in google_storage_bucket.this.lifecycle_rule :
      [for k, v in one(r.condition) : k if k != "with_state" && v != null] == ["age"]
    ])
    error_message = "every rule on the data bucket is conditioned on age alone, so it covers the whole bucket"
  }

  assert {
    condition     = length(google_storage_bucket.this.versioning) == 0
    error_message = "the data bucket is unversioned, so no noncurrent-version rule is needed"
  }
}

run "data_retention_days_is_used" {
  command = plan

  variables {
    data_retention_days = 7
  }

  assert {
    condition = (
      length(google_storage_bucket.this.lifecycle_rule) == 1 &&
      one(one(google_storage_bucket.this.lifecycle_rule).action).type == "Delete" &&
      one(one(google_storage_bucket.this.lifecycle_rule).condition).age == 7
    )
    error_message = "data_retention_days sets the delete age of the one rule"
  }

  # with_state is unknown at plan when unset, so it cannot be asserted absent (factory_bucket.tftest.hcl says the same).
  # Every other condition attribute is known and null when unset.
  assert {
    condition = alltrue([
      for r in google_storage_bucket.this.lifecycle_rule :
      [for k, v in one(r.condition) : k if k != "with_state" && v != null] == ["age"]
    ])
    error_message = "every rule on the data bucket is conditioned on age alone, so it covers the whole bucket"
  }
}

run "data_retention_zero_has_no_rule" {
  command = plan

  variables {
    data_retention_days = 0
  }

  assert {
    condition     = length(google_storage_bucket.this.lifecycle_rule) == 0
    error_message = "0 disables the delete rule"
  }
}

run "data_retention_null_has_no_rule" {
  command = plan

  variables {
    data_retention_days = null
  }

  assert {
    condition     = length(google_storage_bucket.this.lifecycle_rule) == 0
    error_message = "null disables the delete rule"
  }
}

run "data_cold_storage_moves_objects_before_deleting_them" {
  command = plan

  variables {
    data_cold_storage_days  = 10
    data_cold_storage_class = "COLDLINE"
  }

  assert {
    condition = (
      length(google_storage_bucket.this.lifecycle_rule) == 2 &&
      one(one([for r in google_storage_bucket.this.lifecycle_rule : r if one(r.action).type == "SetStorageClass"]).action).storage_class == "COLDLINE" &&
      one(one([for r in google_storage_bucket.this.lifecycle_rule : r if one(r.action).type == "SetStorageClass"]).condition).age == 10 &&
      one(one([for r in google_storage_bucket.this.lifecycle_rule : r if one(r.action).type == "Delete"]).condition).age == 30
    )
    error_message = "cold storage adds a SetStorageClass rule with the class and days next to the delete rule"
  }

  # with_state is unknown at plan when unset, so it cannot be asserted absent (factory_bucket.tftest.hcl says the same).
  # Every other condition attribute is known and null when unset.
  assert {
    condition = alltrue([
      for r in google_storage_bucket.this.lifecycle_rule :
      [for k, v in one(r.condition) : k if k != "with_state" && v != null] == ["age"]
    ])
    error_message = "every rule on the data bucket is conditioned on age alone, so it covers the whole bucket"
  }
}

run "data_cold_storage_class_defaults_to_nearline" {
  command = plan

  variables {
    data_cold_storage_days = 10
  }

  assert {
    condition     = one(one([for r in google_storage_bucket.this.lifecycle_rule : r if one(r.action).type == "SetStorageClass"]).action).storage_class == "NEARLINE"
    error_message = "the cold-storage class is NEARLINE unless set"
  }
}

run "data_cold_storage_without_retention_only_moves_objects" {
  command = plan

  variables {
    data_retention_days    = 0
    data_cold_storage_days = 10
  }

  assert {
    condition = (
      length(google_storage_bucket.this.lifecycle_rule) == 1 &&
      one(one(google_storage_bucket.this.lifecycle_rule).action).type == "SetStorageClass"
    )
    error_message = "with retention off the only rule is the move"
  }
}

run "data_cold_storage_zero_has_no_rule" {
  command = plan

  variables {
    data_cold_storage_days = 0
  }

  assert {
    condition     = length([for r in google_storage_bucket.this.lifecycle_rule : r if one(r.action).type == "SetStorageClass"]) == 0
    error_message = "0 leaves cold storage off"
  }
}

run "rejects_negative_data_retention_days" {
  command = plan

  variables {
    data_retention_days = -1
  }

  expect_failures = [var.data_retention_days]
}

run "rejects_fractional_data_retention_days" {
  command = plan

  variables {
    data_retention_days = 1.5
  }

  expect_failures = [var.data_retention_days]
}

run "rejects_cold_storage_days_at_or_after_retention" {
  command = plan

  variables {
    data_retention_days    = 30
    data_cold_storage_days = 30
  }

  expect_failures = [var.data_cold_storage_days]
}

run "rejects_unknown_cold_storage_class" {
  command = plan

  variables {
    data_cold_storage_days  = 10
    data_cold_storage_class = "STANDARD"
  }

  expect_failures = [var.data_cold_storage_class]
}

run "rejects_negative_cold_storage_days" {
  command = plan

  variables {
    data_cold_storage_days = -1
  }

  expect_failures = [var.data_cold_storage_days]
}

run "rejects_fractional_cold_storage_days" {
  command = plan

  variables {
    data_cold_storage_days = 2.5
  }

  expect_failures = [var.data_cold_storage_days]
}

# Every other switch of this root at the value the runs above do not use, with cold storage on:
# neither rule may depend on any of them.
run "data_retention_does_not_depend_on_other_settings" {
  command = plan

  variables {
    allow_public_api_endpoint = true
    deletion_protection       = false
    regional                  = false
    exposure                  = "tailscale"
    enable_tailscale          = true
    tailscale                 = { tailnet = "tail1234", oauth_client_id = "client-id" }
    data_cold_storage_days    = 10
  }

  assert {
    condition = (
      length(google_storage_bucket.this.lifecycle_rule) == 2 &&
      one(one([for r in google_storage_bucket.this.lifecycle_rule : r if one(r.action).type == "Delete"]).condition).age == 30 &&
      one(one([for r in google_storage_bucket.this.lifecycle_rule : r if one(r.action).type == "SetStorageClass"]).condition).age == 10
    )
    error_message = "neither the delete rule nor the cold-storage rule depends on any other setting of this root"
  }
}
