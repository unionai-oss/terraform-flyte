# Flyte layer (flyte.tf): the flyte-binary release and its service accounts, wired to what the infra root created.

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
run "flyte_release" {
  command = plan

  assert {
    condition     = kubernetes_service_account_v1.task.metadata[0].name == "flyte-task"
    error_message = "task pods get the flyte-task service account"
  }

  assert {
    condition     = kubernetes_service_account_v1.task.metadata[0].annotations["iam.gke.io/gcp-service-account"] == "flyte-task@example-project.iam.gserviceaccount.com"
    error_message = "the task service account names the task Google service account (Workload Identity)"
  }

  assert {
    condition     = yamldecode(helm_release.flyte.values[0]).serviceAccount.annotations["iam.gke.io/gcp-service-account"] == "flyte-backend@example-project.iam.gserviceaccount.com"
    error_message = "the backend service account names the backend Google service account"
  }

  assert {
    condition     = yamldecode(helm_release.flyte.values[0]).serviceAccount.name == "flyte-backend"
    error_message = "the chart's service account is flyte-backend"
  }

  assert {
    condition     = yamldecode(helm_release.flyte.values[0]).console.image.repository == "ghcr.io/unionai-oss/flyteconsole-v2" && can(regex("^[0-9a-f]{40}@sha256:[0-9a-f]{64}$", yamldecode(helm_release.flyte.values[0]).console.image.tag))
    error_message = "the console image is pinned by tag and digest"
  }

  assert {
    condition     = yamldecode(helm_release.flyte.values[0]).configuration.inline.plugins.k8s["resource-tolerations"]["nvidia.com/gpu"][0].key == "nvidia.com/gpu" && yamldecode(helm_release.flyte.values[0]).configuration.inline.plugins.k8s["resource-tolerations"]["nvidia.com/gpu"][0].operator == "Exists"
    error_message = "GPU tasks must tolerate the nvidia.com/gpu taint GKE puts on GPU nodes."
  }

  assert {
    condition     = helm_release.flyte.chart == "flyte-binary" && helm_release.flyte.version == "v2.0.51" && helm_release.flyte.name == "flyte" && helm_release.flyte.namespace == "flyte"
    error_message = "flyte-binary v2.0.51 as release flyte in namespace flyte"
  }

  assert {
    condition     = yamldecode(helm_release.flyte.values[0]).fullnameOverride == "flyte"
    error_message = "fullnameOverride keeps the API Service named flyte-http"
  }

  assert {
    condition = (
      yamldecode(helm_release.flyte.values[0]).configuration.storage.provider == "gcs" &&
      yamldecode(helm_release.flyte.values[0]).configuration.storage.metadataContainer == local.infra.bucket_name &&
      yamldecode(helm_release.flyte.values[0]).configuration.storage.providerConfig.gcs.project == local.infra.project_id
    )
    error_message = "storage is the GCS bucket in the project, with no key: Workload Identity authenticates the pods"
  }

  assert {
    condition = (
      yamldecode(helm_release.flyte.values[0])["flyte-core-components"].runs.storagePrefix == "gs://${local.infra.bucket_name}/runs" &&
      yamldecode(helm_release.flyte.values[0])["flyte-core-components"].dataproxy.upload.storagePrefix == "gs://${local.infra.bucket_name}/runs/uploads"
    )
    error_message = "run data and uploads live under runs/"
  }

  assert {
    condition = (
      yamldecode(helm_release.flyte.values[0]).configuration.database.postgres.host == "10.20.0.3" &&
      yamldecode(helm_release.flyte.values[0]).configuration.database.postgres.options == "sslmode=require" &&
      yamldecode(helm_release.flyte.values[0]).configuration.database.postgres.dbname == "flyte" &&
      yamldecode(helm_release.flyte.values[0]).configuration.database.postgres.username == "flyte"
    )
    error_message = "the database settings point at the Cloud SQL private IP with TLS required"
  }

  assert {
    condition     = yamldecode(helm_release.flyte.values[0]).configuration.inline.executor.defaultK8sServiceAccount == "flyte-task"
    error_message = "task pods run as flyte-task"
  }

  assert {
    condition     = yamldecode(helm_release.flyte.values[0]).ingress.create == false
    error_message = "the chart creates no ingress"
  }

  # The flyte-binary default pool (100 connections) is close to what the smaller Cloud SQL tiers accept.
  assert {
    condition = (
      yamldecode(helm_release.flyte.values[0]).configuration.database.maxOpenConnections == 25 &&
      yamldecode(helm_release.flyte.values[0]).configuration.database.maxIdleConnections == 10
    )
    error_message = "the connection pool is capped at 25 open and 10 idle connections"
  }

  assert {
    condition     = !contains(keys(yamldecode(helm_release.flyte.values[0]).configuration.database.postgres), "password")
    error_message = "the database password stays out of the values"
  }

  assert {
    condition = (
      one(helm_release.flyte.set_sensitive).name == "configuration.database.postgres.password" &&
      one(helm_release.flyte.set_sensitive).value == local.infra.database_password
    )
    error_message = "the database password from the infra state reaches the chart only through set_sensitive"
  }

  # The Workload Identity bindings in the infra root trust exactly the service accounts it outputs; these are the ones
  # the release and the task pods run as.
  assert {
    condition     = kubernetes_service_account_v1.task.metadata[0].namespace == local.infra.service_accounts.task.namespace && kubernetes_service_account_v1.task.metadata[0].name == local.infra.service_accounts.task.name
    error_message = "the task service account is the one the task Google service account trusts"
  }

  assert {
    condition     = helm_release.flyte.namespace == local.infra.service_accounts.backend.namespace && yamldecode(helm_release.flyte.values[0]).serviceAccount.name == local.infra.service_accounts.backend.name
    error_message = "the chart's service account, in the release namespace, is the one the backend Google service account trusts"
  }

  assert {
    condition     = length(kubernetes_service_account_v1.factory) == 0
    error_message = "no factory service accounts unless the infra root has the factory bucket"
  }
}

run "factory_service_accounts_with_the_factory_bucket" {
  command = plan

  override_data {
    target = data.terraform_remote_state.infra
    values = {
      outputs = { for k, v in jsondecode(file("tests/fixtures/spot.json")) : k => v if v != null }
    }
  }

  assert {
    condition     = toset(keys(kubernetes_service_account_v1.factory)) == toset(["factory", "browser"])
    error_message = "one Kubernetes service account for the factory and one for the browser app"
  }

  assert {
    condition = (
      kubernetes_service_account_v1.factory["factory"].metadata[0].name == "flyte-factory" &&
      kubernetes_service_account_v1.factory["factory"].metadata[0].namespace == "flyte" &&
      kubernetes_service_account_v1.factory["factory"].metadata[0].annotations["iam.gke.io/gcp-service-account"] == "factory@example-project.iam.gserviceaccount.com" &&
      kubernetes_service_account_v1.factory["browser"].metadata[0].name == "factory-browser" &&
      kubernetes_service_account_v1.factory["browser"].metadata[0].annotations["iam.gke.io/gcp-service-account"] == "browser@example-project.iam.gserviceaccount.com"
    )
    error_message = "each carries the Google service account that the infra root bound to exactly that name"
  }
}

# db-f1-micro accepts 25 connections in all (infra/outputs.tf: database_max_connections), so a pool of 25 would take
# every one of them. The spot fixture is the db-f1-micro scenario.
run "connection_pool_fits_the_smallest_tier" {
  command = plan

  override_data {
    target = data.terraform_remote_state.infra
    values = {
      outputs = { for k, v in jsondecode(file("tests/fixtures/spot.json")) : k => v if v != null }
    }
  }

  assert {
    condition     = local.infra.database_max_connections == 25
    error_message = "the spot fixture is the db-f1-micro scenario, with 25 connections"
  }

  assert {
    condition = (
      yamldecode(helm_release.flyte.values[0]).configuration.database.maxOpenConnections == 15 &&
      yamldecode(helm_release.flyte.values[0]).configuration.database.maxIdleConnections == 10
    )
    error_message = "on a tier with 25 connections the pool is capped at 15 open (10 kept back) and 10 idle"
  }
}

run "connection_pool_is_25_on_the_default_tier" {
  command = plan

  assert {
    condition = (
      local.infra.database_max_connections == 100 &&
      yamldecode(helm_release.flyte.values[0]).configuration.database.maxOpenConnections == 25 &&
      yamldecode(helm_release.flyte.values[0]).configuration.database.maxIdleConnections == 10
    )
    error_message = "on the default tier (100 connections) the pool stays at 25 open and 10 idle"
  }
}
