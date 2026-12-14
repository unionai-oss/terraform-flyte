# The agent factory's own state bucket, off by default (enable_factory_bucket). It follows the GCP section of
# https://github.com/unionai-oss/flyte-agent-factory/blob/main/docs/terraform-factory-bucket.md. A bucket separate from
# Flyte's own: Flyte deletes and rewrites freely and every task account can read its data, while the factory's state
# needs versioning, a short audit retention and access for the factory only.

locals {
  # The factory's pods and the personal browser app each run as their own Kubernetes service account, in the flyte
  # namespace like the others. Empty when the bucket is off, so everything that iterates over it creates nothing.
  factory_service_accounts = var.enable_factory_bucket ? {
    factory = { namespace = local.service_accounts.backend.namespace, name = var.factory_bucket.factory_service_account }
    browser = { namespace = local.service_accounts.backend.namespace, name = var.factory_bucket.browser_service_account }
  } : {}

  # The engine uses the bucket root: state/, audit/ and browser/, and an object's name reaches IAM conditions as
  # projects/_/buckets/<bucket>/objects/<key>.
  factory_bucket_name   = one(google_storage_bucket.factory[*].name)
  factory_object_prefix = local.factory_bucket_name == null ? null : "projects/_/buckets/${local.factory_bucket_name}/objects/"
}

resource "google_storage_bucket" "factory" {
  # Only with the factory bucket.
  count = var.enable_factory_bucket ? 1 : 0

  name                        = coalesce(var.factory_bucket.name, "${var.name}-factory-${random_id.suffix.hex}")
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  labels                      = local.labels

  # An overwritten or deleted state object stays recoverable.
  versioning {
    enabled = true
  }

  # An optional block: present only with a CMEK key.
  dynamic "encryption" {
    # Google-managed keys unless a CMEK key is given.
    for_each = var.factory_bucket.kms_key_name == null ? [] : [var.factory_bucket.kms_key_name]

    content {
      default_kms_key_name = encryption.value
    }
  }

  # The dispatch lease and every counter are overwritten constantly, so without this the bucket grows by one version per
  # write.
  lifecycle_rule {
    condition {
      with_state                 = "ARCHIVED"
      days_since_noncurrent_time = var.factory_bucket.noncurrent_days
    }
    action {
      type = "Delete"
    }
  }

  # The engine prunes audit/ itself; this is the backstop.
  lifecycle_rule {
    condition {
      matches_prefix = ["audit/"]
      age            = var.factory_bucket.audit_days
    }
    action {
      type = "Delete"
    }
  }

  # The Storage API must be on before the first call.
  depends_on = [google_project_service.apis]
}

resource "google_service_account" "factory" {
  # One per entry of local.factory_service_accounts (factory, browser): empty without the bucket.
  for_each = local.factory_service_accounts

  account_id   = "${var.name}-${each.key}"
  display_name = "Agent factory ${each.key}"

  # The IAM API must be on before the first call.
  depends_on = [google_project_service.apis]
}

resource "google_service_account_iam_member" "factory_workload_identity" {
  # One binding per Kubernetes service account, as for Flyte's own in flyte.tf.
  for_each = local.factory_service_accounts

  service_account_id = google_service_account.factory[each.key].name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${module.gke.identity_namespace}[${each.value.namespace}/${each.value.name}]"
}

# Reads and writes of objects are limited by the object's name. legacyBucketReader is not granted: it lists every object
# name in the bucket, and the listing grant below is the one place that is decided.
resource "google_storage_bucket_iam_member" "factory" {
  # state/ and audit/ only; the browser prefix is not the factory's.
  for_each = var.enable_factory_bucket ? toset(["state/", "audit/"]) : toset([])

  bucket = local.factory_bucket_name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.factory["factory"].email}"

  condition {
    title      = "factory-${trimsuffix(each.value, "/")}"
    expression = "resource.name.startsWith(\"${local.factory_object_prefix}${each.value}\")"
  }
}

# The allow bindings alone separate the prefixes. A tag-conditioned deny on this bucket, exempting the two accounts,
# would stop project-wide roles from reading browser/. It needs org-level roles/iam.denyAdmin, so the README describes
# it and this file does not create it.
resource "google_storage_bucket_iam_member" "browser" {
  # Only with the factory bucket.
  count = var.enable_factory_bucket ? 1 : 0

  bucket = local.factory_bucket_name
  role   = "roles/storage.objectUser"
  member = "serviceAccount:${google_service_account.factory["browser"].email}"

  condition {
    title      = "browser-prefix"
    expression = "resource.name.startsWith(\"${local.factory_object_prefix}browser/\")"
  }
}

# storage.objects.list is evaluated against the bucket, not an object, so a condition on resource.name never matches it
# and the bindings above let nobody list. A custom role with that one permission does, unconditionally: both accounts
# then see every object name in the bucket (never contents: reading stays limited to the prefixes above). Do not put
# anything secret in an object name.
resource "google_project_iam_custom_role" "factory_list" {
  # Only with the factory bucket.
  count = var.enable_factory_bucket ? 1 : 0

  # The suffix because a deleted custom role keeps its ID for seven days, which would block a rebuild.
  role_id     = "${replace(var.name, "-", "_")}_factory_list_${random_id.suffix.hex}"
  title       = "Factory bucket object lister"
  permissions = ["storage.objects.list"]
}

resource "google_storage_bucket_iam_member" "list" {
  # Both accounts; empty without the bucket.
  for_each = local.factory_service_accounts

  bucket = local.factory_bucket_name
  role   = google_project_iam_custom_role.factory_list[0].id
  member = "serviceAccount:${google_service_account.factory[each.key].email}"
}
