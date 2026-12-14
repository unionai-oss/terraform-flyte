# Every value the helm root reads is an output here, under one name (CONVENTIONS section 3): settings both roots need
# are passed through under the variable's own name, derived values get a noun. terraform_remote_state drops the
# sensitive mark, so the helm root wraps the sensitive ones in sensitive() itself.

output "backend_service_account_email" {
  description = "Google service account of the Flyte backend, which the backend's Kubernetes service account is annotated with."
  value       = google_service_account.workload["backend"].email
}

output "browser_service_account_email" {
  description = "Google service account of the agent factory's personal browser app; null without enable_factory_bucket."
  value       = try(google_service_account.factory["browser"].email, null)
}

output "bucket_name" {
  description = "Name of the GCS bucket holding Flyte's data."
  value       = google_storage_bucket.this.name
}

output "cluster_ca_certificate" {
  description = "Base64-encoded cluster CA certificate."
  value       = module.gke.ca_certificate
  sensitive   = true
}

output "cluster_endpoint" {
  description = "GKE control plane endpoint: an IP address, without the https:// scheme."
  value       = module.gke.endpoint
  sensitive   = true
}

output "cluster_name" {
  description = "GKE cluster name."
  value       = module.gke.name
}

output "database_host" {
  description = "Private IP address of the Cloud SQL instance holding Flyte's database (port 5432). Reachable only from inside the VPC."
  value       = google_sql_database_instance.this.private_ip_address
}

output "database_max_connections" {
  description = "Cloud SQL's default max_connections for the database tier, which the helm root sizes the connection pool from."
  # Defaults by instance memory, from https://cloud.google.com/sql/docs/postgres/flags: 25 for the tiny tier
  # (db-f1-micro, 0.6 GB), 50 for the small one (db-g1-small, about 1.7 GB), 100 at 3.75 GB. Every other tier is
  # a custom or larger one, and the smallest dedicated-core tier has 3.75 GB, so 100 is a lower bound for them.
  value = lookup({ "db-f1-micro" = 25, "db-g1-small" = 50 }, var.database.tier, 100)
}

output "database_name" {
  description = "Name of Flyte's database."
  value       = google_sql_database.this.name
}

output "database_password" {
  description = "Password of the database user. The helm root passes it to the chart."
  value       = random_password.database.result
  sensitive   = true
}

output "database_username" {
  description = "Database user Flyte connects as."
  value       = google_sql_user.this.name
}

output "enable_factory_bucket" {
  description = "The enable_factory_bucket input, for the helm root (it creates the factory's Kubernetes service accounts)."
  value       = var.enable_factory_bucket
}

output "enable_tailscale" {
  description = "The enable_tailscale input, for the helm root."
  value       = var.enable_tailscale
}

output "exposure" {
  description = "The exposure input, for the helm root."
  value       = var.exposure
}

output "factory_bucket" {
  description = "URI of the agent factory's state bucket, without a path prefix; null without enable_factory_bucket."
  value       = local.factory_bucket_name == null ? null : "gs://${local.factory_bucket_name}"
}

output "factory_bucket_endpoint" {
  description = "S3-compatible endpoint for the factory bootstrap: empty on GCS, which has none; null without enable_factory_bucket."
  value       = var.enable_factory_bucket ? "" : null
}

output "factory_bucket_region" {
  description = "Location of the agent factory's state bucket; null without enable_factory_bucket."
  value       = var.enable_factory_bucket ? var.region : null
}

output "factory_service_account_email" {
  description = "Google service account of the agent factory's pods; null without enable_factory_bucket."
  value       = try(google_service_account.factory["factory"].email, null)
}

output "factory_service_accounts" {
  description = "Namespace and name of the Kubernetes service accounts of the factory and the browser app. The helm root creates them under these names; null without enable_factory_bucket."
  value       = var.enable_factory_bucket ? local.factory_service_accounts : null
}

output "flyte_config" {
  description = "Minimal config for the flyte CLI and SDK: save it as ~/.flyte/config.yaml or point FLYTECTL_CONFIG at it. Behind OAuth the SDK has no browser sign-in on Google (README: Not covered)."
  value = yamlencode({
    admin = {
      endpoint = "dns:///${trimprefix(local.flyte_url, "https://")}"
      insecure = false
      # On the tailnet, Tailscale already vouches for you.
      authType = "Passthrough"
    }
  })
}

output "flyte_url" {
  description = "URL Flyte is served on."
  value       = local.flyte_url
}

output "kubeconfig_command" {
  description = "Command that writes a kubeconfig entry for the cluster. It needs gke-gcloud-auth-plugin on PATH."
  # The module puts a zonal cluster in zones[0], not the region (main.tf), so gcloud is told which.
  value = "gcloud container clusters get-credentials ${module.gke.name} ${var.regional ? "--region ${var.region}" : "--zone ${local.zones[0]}"} --project ${var.project_id}"
}

output "node_service_account_email" {
  description = "Google service account the GKE nodes run as. It can pull from Artifact Registry only where you grant it roles/artifactregistry.reader."
  value       = module.gke.service_account
}

output "oauth" {
  description = "The oauth input (who may sign in), for the helm root's oauth2-proxy."
  value       = var.oauth
}

output "oauth_callback_url" {
  description = "Redirect URI to register on the Google OAuth client; null when OAuth is off."
  value       = local.oauth ? local.oauth_callback_url : null
}

output "oauth_client_id" {
  description = "Client ID of the Google OAuth client oauth2-proxy signs in with (your oauth_client_id); null when OAuth is off."
  value       = local.oauth ? var.oauth_client_id : null
}

output "oauth_enabled" {
  description = "Whether oauth2-proxy is in front of Flyte: enable_oauth resolved against exposure."
  value       = local.oauth
}

output "oauth_issuer_url" {
  description = "OIDC issuer of Google sign-in; null when OAuth is off."
  value       = local.oauth ? local.google_issuer_url : null
}

output "project_id" {
  description = "GCP project ID, for the helm root (the chart's GCS storage configuration)."
  value       = var.project_id
}

output "public" {
  description = "The public input (hostname and ACME contact), for the helm root."
  value       = var.public
}

output "region" {
  description = "GCP region."
  value       = var.region
}

output "sandbox_runtimes" {
  description = "Which sandbox node pools exist, for the helm root: gvisor (GKE's own RuntimeClass and taint, nothing to install) and microvm, with the node selector and toleration its RuntimeClass must carry because GKE does not set them on this pool."
  value = {
    gvisor = { enabled = var.gvisor_node_pool.enabled }
    microvm = {
      enabled       = var.microvm_node_pool.enabled
      node_selector = local.microvm_scheduling.labels
      toleration    = local.microvm_scheduling.toleration
    }
  }
}

output "service_accounts" {
  description = "Namespace and name of each Kubernetes service account a Google service account here trusts (backend, task). The helm root creates them under these names."
  value       = local.service_accounts
}

output "tailnet_domain" {
  description = "MagicDNS domain of the tailnet (tailscale.tailnet plus the Tailscale suffix); null without tailscale.tailnet."
  value       = local.tailnet_domain
}

output "tailscale" {
  description = "The tailscale input with its defaults applied, for the helm root."
  value       = var.tailscale
}

output "task_service_account_email" {
  description = "Google service account of the task pods, which their Kubernetes service account is annotated with."
  value       = google_service_account.workload["task"].email
}
