# The flyte-binary release and the Kubernetes objects it needs, on the bucket, database and Google service accounts the
# infra root created (../infra/flyte.tf).

locals {
  # Annotations for the Traefik LoadBalancer Service (used by exposure.tf). GKE creates a regional passthrough network
  # load balancer with an external IP from a plain LoadBalancer Service, so none are needed.
  load_balancer_annotations = {}

  # The console image, pinned by tag and digest (`crane digest <image>:<tag>`, or the registry's manifest view); bump
  # both together. The chart renders <repository>:<tag>, so the digest rides in the tag.
  console_image_tag = "21b4f4bf69f3538a656effc9c8c95cd1450e2088@sha256:db4362ec0d3b6940be19f9fdc5c1c53dca5cc912e1463a79c0e2b9fa1b29627b"
}

locals {
  # The chart's default pool is 100 open connections, more than the smaller Cloud SQL tiers accept. The binary runs
  # every component on one pool, in one pod (Recreate rollout), so 25 is plenty; on a tier whose max_connections is
  # lower the cap is 10 below it, which leaves those 10 for Cloud SQL's own sessions and an admin's. db-f1-micro
  # accepts 25 in all, so it gets 15.
  max_open_connections = min(25, local.infra.database_max_connections - 10)
  max_idle_connections = min(10, local.max_open_connections)
}

resource "kubernetes_namespace_v1" "flyte" {
  metadata {
    name = local.infra.service_accounts.backend.namespace
  }
}

# Task pods run as this account (configuration.inline.executor.defaultK8sServiceAccount in the values template).
# The chart creates the backend account itself. GKE Workload Identity maps it to its Google service account through
# the iam.gke.io/gcp-service-account annotation, and the infra root's binding trusts exactly this name.
resource "kubernetes_service_account_v1" "task" {
  metadata {
    name      = local.infra.service_accounts.task.name
    namespace = kubernetes_namespace_v1.flyte.metadata[0].name

    annotations = {
      "iam.gke.io/gcp-service-account" = local.infra.task_service_account_email
    }
  }
}

resource "kubernetes_service_account_v1" "factory" {
  # Only with the factory bucket (an infra setting): the factory's own accounts, which are neither the backend nor the
  # task account, so that bucket stays out of reach of Flyte's pods. One per entry of factory_service_accounts.
  for_each = local.infra.enable_factory_bucket ? local.infra.factory_service_accounts : {}

  metadata {
    name      = each.value.name
    namespace = kubernetes_namespace_v1.flyte.metadata[0].name

    annotations = {
      "iam.gke.io/gcp-service-account" = {
        factory = local.infra.factory_service_account_email
        browser = local.infra.browser_service_account_email
      }[each.key]
    }
  }
}

resource "helm_release" "flyte" {
  name       = "flyte"
  namespace  = kubernetes_namespace_v1.flyte.metadata[0].name
  repository = "https://flyteorg.github.io/flyte"
  chart      = "flyte-binary"
  version    = "v2.0.51"
  timeout    = 900

  values = [templatefile("${path.module}/templates/flyte-values.yaml.tmpl", {
    backend_service_account       = local.infra.service_accounts.backend.name
    backend_service_account_email = local.infra.backend_service_account_email
    bucket                        = local.infra.bucket_name
    claims_jwt_header             = local.identity_headers.claimsJwtHeader
    console_image_tag             = local.console_image_tag
    database_host                 = local.infra.database_host
    database_name                 = local.infra.database_name
    database_username             = local.infra.database_username
    email_header                  = local.identity_headers.emailHeader
    max_idle_connections          = local.max_idle_connections
    max_open_connections          = local.max_open_connections
    oauth                         = local.oauth
    project_id                    = local.infra.project_id
    subject_header                = local.identity_headers.subjectHeader
    task_service_account          = kubernetes_service_account_v1.task.metadata[0].name
  })]

  # Passed separately so it stays out of the plan output.
  set_sensitive = [{
    name  = "configuration.database.postgres.password"
    value = sensitive(local.infra.database_password)
  }]
}
