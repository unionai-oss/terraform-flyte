# The Flyte layer on top of the base in main.tf: object storage, managed Postgres and the Google service accounts that
# Workload Identity maps Flyte's Kubernetes service accounts to. The Kubernetes objects and the flyte-binary release
# that use them are in ../helm/flyte.tf.

locals {
  # Suffixed name for globally unique names (the bucket) and for the Cloud SQL instance, whose name cannot be reused
  # for a week after deletion.
  unique_name = "${var.name}-${random_id.suffix.hex}"

  # Kubernetes service accounts that reach Google APIs: the chart's backend and the task pods' account. The Workload
  # Identity bindings below trust exactly these, and the helm root creates them from the service_accounts output, so
  # the two cannot drift apart.
  service_accounts = {
    backend = { namespace = "flyte", name = "flyte-backend" }
    task    = { namespace = "flyte", name = "flyte-task" }
  }

  # 0 and null both mean off, so one coalesce decides each rule and the validations in variables.tf agree with it.
  data_retention_on    = coalesce(var.data_retention_days, 0) > 0
  data_cold_storage_on = coalesce(var.data_cold_storage_days, 0) > 0

  database_username = "flyte"
  database_name     = "flyte"
}

# main.tf enables the APIs the base calls; these are the two the product layer adds. google_project_service rather
# than relying on them being on already: a call before the service is enabled fails, and disable_on_destroy = false so
# a destroy does not switch off APIs that other things in the project use.
resource "google_project_service" "product_apis" {
  # One resource per API.
  for_each = toset([
    "servicenetworking.googleapis.com",
    "sqladmin.googleapis.com",
  ])

  service            = each.value
  disable_on_destroy = false
}

# Object storage: one bucket for run metadata, inputs, outputs and code bundles. No force_destroy: a bucket that still
# holds objects blocks `terraform destroy` rather than deleting them silently (README: Destroy). Objects older than
# data_retention_days are deleted by the lifecycle rules below, so Flyte's storage does not grow without bound.
resource "google_storage_bucket" "this" {
  name                        = local.unique_name
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  labels                      = local.labels

  # Optional: a cheaper class after data_cold_storage_days.
  dynamic "lifecycle_rule" {
    # Off unless data_cold_storage_days is set.
    for_each = local.data_cold_storage_on ? [var.data_cold_storage_days] : []

    content {
      condition {
        age = lifecycle_rule.value
      }
      action {
        type          = "SetStorageClass"
        storage_class = var.data_cold_storage_class
      }
    }
  }

  # Run metadata, inputs, outputs, code bundles and checkpoints all live here, so older runs stop being inspectable.
  # The bucket is unversioned, so there are no noncurrent versions to expire and this delete frees the storage.
  dynamic "lifecycle_rule" {
    # Off for data_retention_days of 0 or null.
    for_each = local.data_retention_on ? [var.data_retention_days] : []

    content {
      condition {
        age = lifecycle_rule.value
      }
      action {
        type = "Delete"
      }
    }
  }

  # The Storage API must be on before the first call.
  depends_on = [google_project_service.apis]
}

# One Google service account per Kubernetes service account, so the backend's wider grants never reach task pods.
resource "google_service_account" "workload" {
  # Same shape for the backend and the task account, so one resource with two instances.
  for_each = local.service_accounts

  account_id   = "${var.name}-${each.key}"
  display_name = "Flyte ${each.key}"

  # The IAM API must be on before the first call.
  depends_on = [google_project_service.apis]
}

# The member names exactly one Kubernetes service account, so no other pod can impersonate the Google service account.
resource "google_service_account_iam_member" "workload_identity" {
  # One binding per Kubernetes service account.
  for_each = local.service_accounts

  service_account_id = google_service_account.workload[each.key].name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${module.gke.identity_namespace}[${each.value.namespace}/${each.value.name}]"
}

# Per-bucket grants. objectAdmin does not include storage.buckets.get, which the storage client calls at startup, hence
# the legacy bucket reader. The backend manages objects (including deleting them); GCS has no read-write role without
# delete, so task pods get objectUser, which can also delete: the bucket holds nothing but Flyte's own data.
resource "google_storage_bucket_iam_member" "backend" {
  # Each role is its own member resource.
  for_each = toset(["roles/storage.objectAdmin", "roles/storage.legacyBucketReader"])

  bucket = google_storage_bucket.this.name
  role   = each.value
  member = "serviceAccount:${google_service_account.workload["backend"].email}"
}

resource "google_storage_bucket_iam_member" "task" {
  # Each role is its own member resource.
  for_each = toset(["roles/storage.objectUser", "roles/storage.legacyBucketReader"])

  bucket = google_storage_bucket.this.name
  role   = each.value
  member = "serviceAccount:${google_service_account.workload["task"].email}"
}

# iam.serviceAccounts.signBlob: the backend signs the upload URLs it hands the SDK (code bundles) as itself, which with
# Workload Identity has no private key to sign with. Scoped to the account itself rather than the project.
resource "google_service_account_iam_member" "backend_token_creator" {
  service_account_id = google_service_account.workload["backend"].name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${google_service_account.workload["backend"].email}"
}

# Managed Postgres reachable only through the VPC: Cloud SQL runs in Google's network, peered to this one through a
# reserved range (private services access), and has no public IP.
resource "google_compute_global_address" "private_services" {
  name          = "${var.name}-private-services"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  prefix_length = 20
  network       = module.network.network_self_link

  # The Compute API must be on before the first address is reserved.
  depends_on = [google_project_service.apis]
}

resource "google_service_networking_connection" "private_services" {
  network                 = module.network.network_self_link
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.private_services.name]

  # Without it destroy fails while Cloud SQL's producer network still counts the connection as in use; deleting the
  # network removes the peering anyway.
  deletion_policy = "ABANDON"

  # The Service Networking API must be on before the peering is created.
  depends_on = [google_project_service.product_apis]
}

# The password lives in this root's state (the helm root reads it from there) and in the Helm release; use an
# encrypted remote backend for both (README).
resource "random_password" "database" {
  length  = 32
  special = false
}

resource "google_sql_database_instance" "this" {
  name             = local.unique_name
  region           = var.region
  database_version = "POSTGRES_${var.database.version}"

  # Terraform's own protection and the API's, both from the one switch that also protects the cluster.
  deletion_protection = var.deletion_protection

  settings {
    tier                        = var.database.tier
    edition                     = "ENTERPRISE"
    availability_type           = var.database.availability_type
    disk_size                   = var.database.disk_size_gb
    disk_autoresize             = true
    deletion_protection_enabled = var.deletion_protection
    user_labels                 = local.labels

    ip_configuration {
      ipv4_enabled    = false
      private_network = module.network.network_self_link
      # Flyte connects with sslmode=require; plain connections are refused.
      ssl_mode = "ENCRYPTED_ONLY"
    }

    backup_configuration {
      enabled = true
    }
  }

  # The peering has to exist before an instance can take a private IP in it.
  depends_on = [google_service_networking_connection.private_services]
}

resource "google_sql_database" "this" {
  name     = local.database_name
  instance = google_sql_database_instance.this.name
}

resource "google_sql_user" "this" {
  name     = local.database_username
  instance = google_sql_database_instance.this.name
  password = random_password.database.result

  # The role owns the tables Flyte created, so Postgres refuses to drop it ("role cannot be dropped because some
  # objects depend on it") and destroy would fail. The instance is deleted in the same destroy, which takes the role
  # with it, so Terraform only forgets it.
  deletion_policy = "ABANDON"
}
