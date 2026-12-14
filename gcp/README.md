# Flyte on GCP

Terraform that deploys open-source [Flyte 2](https://www.union.ai/docs/v2/flyte/) (`flyte-binary` chart) on Google
Kubernetes Engine: a VPC with Cloud NAT and a private GKE cluster (regional unless `regional = false`), a GCS bucket,
Cloud SQL for PostgreSQL on a private IP, GKE Workload Identity for Flyte's service accounts, and a front door that is
either a Tailscale tailnet or a public hostname behind Google sign-in. Optional add-ons: Tailscale access and the Flyte
MCP server. Optional extra: the agent factory's own state bucket.

Two root modules, applied in order: `infra/` creates everything through the Google Cloud APIs, then `helm/` installs
everything through the Kubernetes API. `helm/` reads all it needs from the state of `infra/`; nothing is copied between
the two by hand.

Validated (fmt, validate, tflint, terraform test with mock providers) but **not yet applied live**: there were no GCP
credentials where this was written, so no `plan` against a real project and no `apply` has run. Quotas, machine types,
GKE versions offered in your region and real network reachability are not verified.

There is no upgrade path between versions of this folder: when a change replaces the cluster, the network or the
database, tear it down and build it again (Destroy, then Apply). There are no `moved` blocks or state migrations.

## What it creates

`infra/`:

| File | Resources |
| --- | --- |
| `main.tf` | The base, identical to `terraform-union-dataplane/gcp/infra`: API enablement; VPC and private node subnet with pod and service secondary ranges and Private Google Access (`terraform-google-modules/network`); Cloud Router and Cloud NAT with dynamic port allocation (`terraform-google-modules/cloud-router`); a private GKE cluster, regional by default, with Workload Identity (`terraform-google-modules/kubernetes-engine//modules/beta-private-cluster`), the node service account the module creates, and its pools: `system` (by default 3 non-burstable nodes, one per zone), optional `worker` and `gpu` pools that scale from zero, and an optional `buildkit-pool`. Every pool except the BuildKit one can run on Spot VMs (Spot nodes and graceful shutdown). |
| `flyte.tf` | The APIs the product adds (`servicenetworking`, `sqladmin`); one GCS bucket (uniform access, public access prevented); Google service accounts `<name>-backend` and `<name>-task`, bound by Workload Identity to the Kubernetes service accounts `flyte/flyte-backend` and `flyte/flyte-task` and nothing else, with their bucket roles and, for the backend, a token-creator grant on itself (it signs upload URLs); the reserved range and service networking connection for private services access; a Cloud SQL for PostgreSQL 17 instance with no public IP and encrypted connections only, the `flyte` database and user, and a `random_password`. |
| `exposure.tf` | No resources: the exposure mode, whether OAuth is on, and the Flyte URL, which the OAuth client's redirect URI needs. |
| `oauth.tf` | No resources: Google's OIDC issuer and the callback URL. Terraform cannot create a Google OAuth client, so you do (Prerequisites). |
| `factory_bucket.tf` | Optional (`enable_factory_bucket`): the agent factory's state bucket, its two Google service accounts and their grants (Agent factory bucket). |

`helm/`:

| File | Resources |
| --- | --- |
| `main.tf` | The helm base, identical to `terraform-union-dataplane/gcp/helm`: the remote state of `infra/` and the `kubernetes` and `helm` providers, which reach the cluster with `gke-gcloud-auth-plugin`. No device plugin: GKE installs the GPU driver and runs the plugin itself. With the microVM pool: the `kata-deploy` release and the `kata-clh` RuntimeClass (Sandbox node pools). |
| `flyte.tf` | The `flyte` namespace, the `flyte-task` service account, the factory's service accounts when the bucket is on, and the `flyte-binary` `v2.0.51` Helm release (values in `templates/flyte-values.yaml.tmpl`; the console image is pinned by tag and digest). |
| `exposure.tf` | The front door (Exposure): Traefik, cert-manager (public only), the Flyte and discovery Ingresses, and the `load_balancer_address` lookup. In public mode a `time_sleep` that gives GKE time to delete Traefik's load balancer on destroy. |
| `oauth.tf` | When OAuth is on: a cookie secret and oauth2-proxy. |
| `tailscale.tf` | Add-on: Tailscale operator and the Ingress for the tailnet. |
| `mcp.tf` | Add-on: the Flyte MCP server. |

Base modules: `terraform-google-modules/network/google` `18.3.1`, `terraform-google-modules/cloud-router/google`
`9.1.0` (the network module has no NAT) and `terraform-google-modules/kubernetes-engine/google//modules/beta-private-cluster`
`47.0.0` (the beta variant, for GKE Sandbox: Upgrading). This folder declares no network, subnetwork or cluster resource of its own. The GKE module declares the
`kubernetes` provider for kube-system ConfigMaps (ip-masq-agent, kube-dns), but each is behind an input `infra/` leaves
at its default, so `infra/` pins the provider for the module, never configures it and never talks to the Kubernetes
API. Everything else is provider resources and Helm charts, pinned exactly: `flyte-binary` v2.0.51, `traefik` 42.2.0,
`cert-manager` v1.21.3, `oauth2-proxy` 10.7.1, `tailscale-operator` 1.104.2, and, with the microVM pool, `kata-deploy` 4.4.0 (Sandbox node pools). Providers besides the shared pins:
`hashicorp/time` `~> 0.13` and `hashicorp/random` `~> 3.7` in `helm/` (the destroy pause, the cookie secret).
`helm/` declares no Google provider.

## Prerequisites

Every command in this README runs from the root of the `terraform-flyte` repository (the folder that holds `gcp/` and
`examples/`), which is what the `-chdir=gcp/...` and `../../examples/...` paths assume.

- Terraform `>= 1.11.0, < 2.0.0` (validated with 1.16.6) and the **gcloud CLI**, signed in for Application Default
  Credentials: `gcloud auth application-default login` (or `GOOGLE_APPLICATION_CREDENTIALS`, or workload identity
  federation). Credentials are never Terraform variables. For the helm apply also **`gke-gcloud-auth-plugin` on `PATH`**
  (`gcloud components install gke-gcloud-auth-plugin`): the Kubernetes and Helm providers run it with
  `--use_application_default_credentials`, the same login as the infra root's `google` provider, so no cluster
  credential is stored and none expires during the chart's wait. `kubectl` and the `kubeconfig_command` output use the
  plugin too.
- A billing-enabled project with the **Cloud Resource Manager** and **Service Usage** APIs already enabled (Terraform
  needs them to enable the rest). One-time setup, with your own project ID:

  ```bash
  gcloud auth application-default login
  gcloud auth application-default set-quota-project <project-id>
  gcloud config set project <project-id>
  gcloud services enable cloudresourcemanager.googleapis.com serviceusage.googleapis.com --project <project-id>
  ```

  `infra/` then enables `compute`, `container`, `iam`, `iamcredentials`, `storage`,
  `artifactregistry`, `servicenetworking` and `sqladmin` itself, and leaves them on after a destroy. Permission to
  create the resources and grant IAM roles, such as Owner on the project.
- Compute quota for the node pools in the region (and for the GPU type, if you enable that pool: it must exist in every
  zone used, otherwise set `zones`).
- **A route to the GKE API endpoint for the helm apply** (the infra apply only talks to Google APIs). The endpoint is
  public (the nodes are private), and it is never open to any address by default: `master_authorized_networks` is
  required and must include the address you run the helm apply from, as a `/32` (an empty list is rejected unless
  `allow_public_api_endpoint = true`). To find your address, ask any "what is my IP" service from the machine that will
  run Terraform (the address the internet sees, which is your NAT's if you are behind one; it changes if you move).
  Access still needs your Google identity to hold a Kubernetes role: the identity that creates the cluster is its owner.
- For `exposure = "public"`: a **Google OAuth client** and a DNS name you control (below). After the helm apply, create
  an A record from the name to the `load_balancer_address` output (on GKE the load balancer has an IP address).
- For `exposure = "tailscale"`: a tailnet with MagicDNS and HTTPS enabled, an ACL tag for the proxies (default
  `tag:k8s`) owned by `tag:k8s-operator`, and a Tailscale OAuth client with the `Devices: Core` and `Auth Keys` write
  scopes (see the operator docs), created with the tag `tag:k8s-operator` so it may mint keys for devices carrying that
  tag and the proxies' tags (the operator itself keeps the default tag `tag:k8s-operator`). The tailnet name for
  `tailscale.tailnet` is on the DNS page of the Tailscale admin console (the MagicDNS name, a short
  name followed by Tailscale's domain suffix: give only the short name). Pass its secret to the helm apply with
  `TF_VAR_tailscale_oauth_client_secret`.

**The Google OAuth client** (whenever OAuth is on: always for public, `enable_oauth = true` on the tailnet). Terraform
cannot create one, so in the Cloud console, under APIs & Services, configure the OAuth consent screen (Internal if the
project belongs to a Google Workspace organization and only its users sign in, otherwise External). An External app
starts in the **Testing** publishing status, where only the test users you list on the consent screen can sign in: add
them there, or publish the app (the `openid`, `email` and `profile` scopes oauth2-proxy asks for need no Google
verification). Then create Credentials, OAuth client ID, type **Web application**, with the authorized redirect URI
`<flyte url>/oauth2/callback`: `https://<public.hostname>/oauth2/callback` in public mode,
`https://<tailscale.flyte_hostname>.<tailnet>.ts.net/oauth2/callback` on the tailnet. You know it before anything is
built, and the `oauth_callback_url` output of `infra/` prints the same value to check. Put the client ID in
`oauth_client_id` (not a secret; `infra/` input) and give the helm apply the secret in `TF_VAR_oauth_client_secret`
(a secret lives in the root that uses it, so it never reaches the infra state).

## Apply

1. The cloud resources:

   ```bash
   terraform -chdir=gcp/infra init && terraform -chdir=gcp/infra apply -var-file=../../examples/gcp/infra/tailscale.tfvars
   ```

2. Fetch the cluster credentials and check you can reach the API (this is the route the helm apply needs, so a failure
   here means `master_authorized_networks` lacks your address):

   ```bash
   $(terraform -chdir=gcp/infra output -raw kubeconfig_command)
   kubectl get nodes
   ```

   The nodes are the system pool's, one per zone. On the cheapest path the command carries `--zone`.

3. The chart and the front door, with the secrets for the mode you chose in the environment:

   ```bash
   terraform -chdir=gcp/helm init && terraform -chdir=gcp/helm apply -var-file=../../examples/gcp/helm/tailscale.tfvars
   ```

Use the same scenario in both roots, edited for your values: `tailscale.tfvars` (tailnet only, no OAuth; the helm one
turns MCP on), `public.tfvars` (public, OAuth for an allowed email domain; the helm one sets nothing), `spot.tfvars`
(the cheapest path, below: every pool on Spot, nothing that needs more than Owner) or `factory.tfvars` (the agent factory's
cluster: the tailnet, every pool on Spot, the sandbox pools and the factory's bucket; see The agent factory cluster). Every choice about the deployment (exposure mode, OAuth,
Tailscale, the pools, the factory bucket) is an `infra/` input, so a misconfiguration fails the first plan, before
anything is built. `helm/` takes only the MCP add-on, the two client secrets and `infra_state`. `region` and
`project_id` have no default. A second deployment in the same project needs a different `name`. A helm plan before the
infra apply fails with "No stored state was found".

What you set, per mode:

| | `tailscale` | `public` |
| --- | --- | --- |
| `infra/` | `project_id`, `region`, `master_authorized_networks`, `exposure = "tailscale"`, `enable_tailscale = true`, `tailscale.tailnet`, `tailscale.oauth_client_id` | `project_id`, `region`, `master_authorized_networks`, `exposure = "public"`, `public.hostname`, `public.acme_email`, `oauth` (an allowed domain or email), `oauth_client_id` |
| `helm/` | `TF_VAR_tailscale_oauth_client_secret` | `TF_VAR_oauth_client_secret` |
| Optional OAuth on the tailnet | also `enable_oauth = true`, `oauth`, `oauth_client_id`, and `TF_VAR_oauth_client_secret` | always on |

## State and backends

Neither root has a `backend` block: where state lives is your choice.

1. **First run, nothing configured:** both roots use local state, and `helm/` reads `../infra/terraform.tfstate`
   (`infra_state` defaults to that).
2. **Remote state (recommended):** add a `backend.tf` to both roots, for example a `gcs` backend, then tell `helm/`
   where the infra state is, once, in its tfvars, with the same settings as the infra backend block:
   ```hcl
   infra_state = { backend = "gcs", config = { bucket = "example-tfstate", prefix = "flyte/gcp/infra" } }
   ```
3. Both states are secrets. `infra/` holds the database password; `helm/` holds it again (it reads it from `infra/`
   and passes it to the Flyte release), plus the cookie secret and the client secrets. Use a bucket with encryption at
   rest and restricted access, and give the helm runner read-only access to the infra state.

Terraform workspaces are not supported: `helm/` reads the infra root's default workspace.

## Destroy, in reverse

```bash
terraform -chdir=gcp/helm  destroy -var-file=../../examples/gcp/helm/tailscale.tfvars
terraform -chdir=gcp/infra apply   -var-file=../../examples/gcp/infra/tailscale.tfvars -var deletion_protection=false
gcloud storage rm --all-versions "gs://$(terraform -chdir=gcp/infra output -raw bucket_name)/**"
terraform -chdir=gcp/infra destroy -var-file=../../examples/gcp/infra/tailscale.tfvars -var deletion_protection=false
```

`helm/` first. In public mode it removes Traefik's load balancer and then waits two minutes
(`time_sleep.traefik_destroy`, `count = 0` on the tailnet) for GKE to delete it and its firewall rules. Destroying
`infra/` first deletes the cluster under the releases; recovering takes `terraform -chdir=gcp/helm state rm` of
everything. The helm destroy needs the same `TF_VAR_tailscale_oauth_client_secret` / `TF_VAR_oauth_client_secret` in the
environment as the apply, because the variable validations run on a destroy plan too.

`deletion_protection` (default `true`) protects the cluster and the Cloud SQL instance, so turn it off with an apply
before the destroy. Neither GCS bucket has `force_destroy`: a bucket that still holds objects blocks the destroy, so
empty it first, versions included (the `gcloud storage rm` line above does it for Flyte's bucket, which is not
versioned; the factory bucket is). With the factory bucket on, empty it too, with the `factory_bucket` output
(`gs://<bucket>`). `rm` of the `/**` pattern removes the objects and leaves the bucket for the destroy; `rm -r` of the
bare `gs://<bucket>` would delete the bucket itself:

```bash
gcloud storage rm --all-versions "$(terraform -chdir=gcp/infra output -raw factory_bucket)/**"
```

The database user is created with `deletion_policy = "ABANDON"`: Postgres refuses to drop a role that owns the tables
Flyte created, and the instance goes in the same destroy anyway. The private services connection is created with
`deletion_policy = "ABANDON"`, because Google refuses to remove it while the producer network still lists it; deleting
the VPC removes the peering. If the destroy of the reserved range or the network fails on a peering that is still
listed, wait a few minutes after the database is gone and run it again.

## Inputs

`infra/`:

| Variable | Meaning |
| --- | --- |
| `project_id`, `region` | Required, no default. |
| `exposure` | Required: `tailscale` or `public`. |
| `name` | Prefix for resource names and the cluster name (default `flyte`). 1-22 characters: lowercase letters, digits and hyphens, starting with a letter and not ending in a hyphen (service account IDs add up to 8 characters and Google allows 30). Must not start with `goog` or contain `google`: Cloud Storage refuses bucket names like that. |
| `labels` | Extra labels merged over `managed-by` and `stack`. |
| `database` | `{ tier = "db-custom-1-3840", availability_type = "ZONAL", disk_size_gb = 10, version = "17" }`. Enterprise edition, private IP only. The default is the smallest dedicated-core size, zonal, for trials; for production use `REGIONAL` and a larger tier. The disk grows by itself. Cloud SQL sets `max_connections` from the tier's memory, so a smaller tier accepts fewer connections. The `database_max_connections` output is Cloud SQL's default for the tier (25 for `db-f1-micro`, 50 for `db-g1-small`, otherwise 100, a lower bound), and the Flyte connection pool is capped at the smaller of 25 and that value minus 10, which is kept back for Cloud SQL's own and admin sessions (`configuration.database.maxOpenConnections` in `helm/templates/flyte-values.yaml.tmpl`; the chart's default is 100): 25 open on a dedicated-core tier, 15 on `db-f1-micro`. Check yours with `SHOW max_connections;`. |
| `data_retention_days` | Default `30`: delete objects from Flyte's bucket this many days after they were written. `0` or `null` keeps everything (no rule). Whole days only. See Data retention. |
| `data_cold_storage_days`, `data_cold_storage_class` | Off by default (`null` or `0`). Move objects to the class (`NEARLINE` default, `COLDLINE` or `ARCHIVE`) this many days after they were written; must be less than `data_retention_days`. See Data retention. |
| `regional` | Default `true`: a regional cluster, three control-plane replicas, and GKE's cluster management fee applies. `false` makes a zonal cluster: one control plane in the first zone, free under GKE's free tier for one zonal cluster per billing account, a 99.5% control-plane SLA (99.95% regional), and the Kubernetes API unavailable while the control plane is upgraded. With it the default `zones` is one zone instead of three. Changing it re-creates the cluster (The cheapest install). |
| `kubernetes_version` | Minimum control-plane minor (default `1.35`). Spot graceful shutdown needs 1.35.0-gke.1171000 or later; a minor such as `1.35` resolves to the newest patch your REGULAR channel offers, so confirm that is at or above that build. Not checked against a live project. |
| `system_node_pool`, `worker_node_pool`, `gpu_node_pool`, `buildkit_node_pool` | One object per pool; the last three carry `enabled` (worker and GPU off by default, so without a worker pool task pods run on the system pool). The worker and GPU pools scale from zero; counts are per zone. Each of the first three has `spot` (default `false`). `system_node_pool.disk_size_gb` (default 100, the GKE module's own default) is each system node's boot disk; `e2-medium` (shared-core) is accepted only when `regional = false`, the cheapest path; `e2-micro`, `e2-small`, `f1-micro` and `g1-small` are rejected, because the README's own arithmetic leaves them short of what flyte-binary needs next to GKE's pods (The cheapest install). `buildkit_node_pool` is in the shared `main.tf` for the dataplane's image builder and is off here; Flyte installs nothing that uses it. |
| `enable_dataplane_v2` | Default `true`: Dataplane V2, which enforces NetworkPolicy itself (the Calico addon is then off). Fixed when the cluster is created. `false` uses the legacy datapath with Calico (NetworkPolicy enforcement). |
| `autoscaling_profile` | `BALANCED` (default) or `OPTIMIZE_UTILIZATION`: the cluster autoscaler's profile. Node auto-provisioning stays off. |
| `gvisor_node_pool`, `microvm_node_pool` | Optional sandbox pools, off by default, always Spot, scaling from zero: `{ enabled, machine_type, disk_size_gb = 50, max_nodes_per_zone = 1 }`, with `c3d-standard-4` and `n2-standard-4` as the machine types. Sandbox node pools. |
| `spot_shutdown_grace_period` | `{ total_seconds = 120, critical_pods_seconds = 15 }`, whole seconds only: graceful shutdown for every pool with `spot = true` except the system pool; `null` turns it off (Spot nodes and graceful shutdown). |
| `master_authorized_networks`, `allow_public_api_endpoint` | See Prerequisites. `master_authorized_networks` is required (non-empty) unless `allow_public_api_endpoint = true`. |
| `master_ipv4_cidr_block`, `nodes_cidr`, `pods_cidr`, `services_cidr`, `zones` | Base, same as the dataplane: the control plane's `/28`, the network ranges (the pod range cannot be resized without recreating the pools), and the zones (default: the first three that a live lookup reports UP, the first one when `regional = false`, so the set can change between plans; set `zones` to pin it. In a zonal cluster the first zone holds the control plane and the others only nodes). |
| `deletion_protection` | Default `true`: the cluster and the database. Set `false` with an apply before destroying. |
| `public`, `oauth`, `oauth_client_id`, `enable_oauth` | Public mode, who may sign in, the Google OAuth client's ID, and OAuth on the tailnet. |
| `enable_tailscale`, `tailscale` | Tailscale add-on (installed by `helm/`). |
| `enable_factory_bucket`, `factory_bucket` | The agent factory's state bucket (Agent factory bucket). |

`helm/`:

| Variable | Meaning |
| --- | --- |
| `infra_state` | Where the infra state is (State and backends). Default: `../infra/terraform.tfstate`. |
| `oauth_client_secret` | Required when OAuth is on; set it with `TF_VAR_oauth_client_secret`. The secret of the Google OAuth client whose ID is `infra/`'s `oauth_client_id`. An input of this root, not of `infra/`, so it never reaches the infra state that this root reads in full. |
| `tailscale_oauth_client_secret` | Required when `infra/` has `enable_tailscale = true`; set it with `TF_VAR_tailscale_oauth_client_secret`. Same reason. |
| `enable_mcp`, `mcp` | MCP add-on. |

## Outputs

`infra/`: `backend_service_account_email`, `browser_service_account_email`, `bucket_name`, `cluster_ca_certificate`
(sensitive), `cluster_endpoint` (sensitive, an IP address without scheme), `cluster_name`, `database_host`,
`database_max_connections`, `database_name`, `database_password` (sensitive), `database_username`,
`enable_factory_bucket`, `enable_tailscale`, `exposure`, `factory_bucket`, `factory_bucket_endpoint`,
`factory_bucket_region`, `factory_service_account_email`, `factory_service_accounts`, `flyte_config`, `flyte_url`,
`kubeconfig_command`, `node_service_account_email`, `oauth`, `oauth_callback_url`, `oauth_client_id`, `oauth_enabled`,
`oauth_issuer_url`, `project_id`, `public`, `region`, `sandbox_runtimes`, `service_accounts`, `tailnet_domain`, `tailscale`,
`task_service_account_email`. Most exist for `helm/`; `enable_factory_bucket`, `enable_tailscale`, `exposure`, `oauth`,
`public` and `tailscale` pass the inputs of the same name through. The `factory_*` and `browser_*` outputs,
`oauth_callback_url`, `oauth_client_id` and `oauth_issuer_url` are null (so absent from the state) when their feature is
off. `oauth_callback_url` is the redirect URI to register on the Google OAuth client.

`helm/`: `load_balancer_address`, `mcp_url`, `sandbox_runtime_classes`.

`flyte_config` is a minimal `~/.flyte/config.yaml` for the `flyte` CLI and SDK
(`terraform -chdir=gcp/infra output -raw flyte_config`); see Not covered for sign-in behind OAuth. `kubeconfig_command`
writes a kubeconfig for `kubectl`; it needs `gke-gcloud-auth-plugin`.

## Exposure

`exposure` has no default; choose one.

| | `tailscale` | `public` |
| --- | --- | --- |
| URL | `https://<tailscale.flyte_hostname>.<tailnet MagicDNS name>` | `https://<public.hostname>` |
| Needs | `enable_tailscale = true`, `tailscale.tailnet`, `tailscale.oauth_client_id`, `tailscale_oauth_client_secret` | `public.hostname`, `public.acme_email`, a DNS record, the Google OAuth client |
| Front door | Tailscale Ingress to the Flyte Services | Traefik `LoadBalancer` (a GKE regional passthrough network load balancer with an external IP), TLS from cert-manager (Let's Encrypt, HTTP-01) |
| OAuth | off; `enable_oauth = true` adds Traefik and oauth2-proxy | always on (`enable_oauth = false` is rejected) |

With OAuth on, requests pass Traefik's `strip-identity` middleware (removes any client-sent `X-Auth-Request-*`
headers) and then forward-auth to oauth2-proxy, which signs users in with **Google**. Flyte attributes runs from
`X-Auth-Request-User` / `X-Auth-Request-Email`; on the tailnet without OAuth, from `Tailscale-User-Login`. `oauth`
(`allowed_email_domains`, `allowed_emails`) must have at least one entry when OAuth is on, so turning it on never admits
every Google account: anyone with a Google account can reach the sign-in page as far as Google is concerned, and the
allow lists in oauth2-proxy decide who gets through. With the consent screen set to Internal, Google also limits it to
your organization.

oauth2-proxy uses its generic `oidc` provider with the issuer `https://accounts.google.com`, the client ID from `infra/`
and the client secret from `helm/`. Its only upstream is `static://202`, and Traefik forward-auths to the oauth2-proxy
root: it answers 202 for a signed-in session, redirects a browser to sign-in, and answers 401 (no redirect) for
`/flyteidl2.*` and `/flyte-mcp` (`api-route`) and for JSON clients. `/` redirects to the console at `/v2`. Sign out in
the console goes through `/oauth2/sign_out`; the Google session is not ended.

**Tailscale without OAuth** (the default tailnet setup): tagged devices on the tailnet get no `Tailscale-User-*`
headers, so Flyte falls back to reading an unverified bearer JWT for `executed_by` when the client sends one. That is
attribution, not authorization; access control in this mode is your tailnet ACL.

In-cluster callers (task pods, the MCP server) call `http://flyte-http.flyte.svc.cluster.local:8090` with no
credentials: the cluster network is the trust boundary, so do not run untrusted workloads in this cluster.

## Private cluster and admission webhooks

The nodes are private, and on a private GKE cluster the control plane reaches nodes only on ports 443 and 10250.
`flyte-binary`'s pod webhook listens on 9443, so without a firewall rule the API server's admission calls to it time
out and pod creation fails. The shared `main.tf` therefore sets the module's `add_master_webhook_firewall_rules = true`
and `firewall_inbound_ports = ["8443", "9443"]`, which creates one rule from the control plane's range to the nodes on
those ports (the module's own default list also has 15017, Istio's, which nothing here uses). A webhook on any other
port needs its port added to that list.

## Storage and workload identity

`configuration.storage.provider` is `gcs` with the project and **no key**: the chart writes an empty service account
key for it, so the storage client uses Application Default Credentials, which on GKE are the Google service account
that Workload Identity maps the pod's Kubernetes service account to. Two Google service accounts, one per Kubernetes
service account in the `flyte` namespace (the `service_accounts` output, which `helm/` creates them from, so the two
cannot drift apart): `<name>-backend` for `flyte-backend` (the chart's account) and `<name>-task` for `flyte-task` (task
pods, `executor.defaultK8sServiceAccount`). Each binding names exactly one Kubernetes service account
(`roles/iam.workloadIdentityUser` on `<project>.svc.id.goog[flyte/<name>]`), and each Kubernetes service account is
annotated with `iam.gke.io/gcp-service-account`. Bucket roles are granted on Flyte's bucket only: the backend gets
`objectAdmin` and `legacyBucketReader` (the storage client calls `buckets.get` at start-up, which `objectAdmin` lacks);
task pods get `objectUser` and `legacyBucketReader`. GCS has no read-write role without delete, so task pods can delete
objects in Flyte's own bucket, which holds nothing else. The backend may also sign as itself
(`roles/iam.serviceAccountTokenCreator` on its own account), because it signs the upload URLs it gives the SDK and a
Workload Identity pod has no private key to sign with. Storage prefixes are `gs://<bucket>/runs` and
`gs://<bucket>/runs/uploads`.

The database is Cloud SQL for PostgreSQL in Google's network, peered to the VPC through a reserved `/20` range
(private services access), with no public IP and `ssl_mode = ENCRYPTED_ONLY`. Pods reach it from the cluster's pod
range because the cluster is VPC-native. Flyte connects with `sslmode=require`; its password is a `random_password` in
the infra state.

This path follows the chart, provider and GKE documentation but has not been exercised against a live project.

## Data retention

Flyte never deletes its own data, so the bucket would grow for good. `data_retention_days` (default `30`) adds a
lifecycle rule to Flyte's bucket that deletes every object that many days after it was written; `0` or `null` turns the
rule off and keeps everything. Objects older than that are deleted: run metadata, inputs and outputs, code
bundles and checkpoints, so runs and run history older than the age can no longer be inspected, resumed or re-run.
Raise it before you need the history, not after: the bucket is not versioned, and although GCS keeps a deleted object for
its default soft-delete period (7 days) before removing it for good, do not count on that to recover data. This root
creates one bucket (the `bucket_name` output) that holds all of Flyte's data, run outputs included, so the one rule
covers it; buckets this root did not create are not managed by it.

The rule applies to objects already in the bucket, not only to new ones. The first `terraform apply` after you upgrade
to a version that has this variable, left at the default, deletes everything written more than 30 days ago as soon as
the storage service next runs its lifecycle job, with no confirmation. To keep existing data, set `data_retention_days`
to `0`, `null` or an age longer than your oldest data before that apply.

The UI still lists runs whose data has been deleted, and opening their inputs or outputs fails. Cached task outputs older
than the age are deleted too, so a later run that hits such a cache entry can fail: turn caching off or bump the cache
version for long-lived caches, or raise the age.

`data_cold_storage_days` is off by default. Set it, below `data_retention_days`, and objects move to
`data_cold_storage_class` (`NEARLINE`, `COLDLINE` or `ARCHIVE`) that many days after they were written, before the delete
rule removes them. Each class bills a minimum storage duration (30, 90 and 365 days): an object deleted sooner is charged
for the rest of it, so cold storage only saves money when the retention is longer than the class's minimum plus the days
before the move.

The Terraform state backend bucket is yours and this repo never creates it, so it never gets a rule. The optional agent
factory bucket (`enable_factory_bucket`) is excluded too: its state is not Flyte's data, and it keeps its own noncurrent
version and `audit/` rules only.

## Add-ons

**Tailscale** (`enable_tailscale`): installs the operator and, in tailscale mode, the Ingress that publishes Flyte on
the tailnet. `tailscale.tailnet` is the MagicDNS name without its domain suffix (for example `tail1234`); the code
appends it.

**MCP** (`enable_mcp`): runs the Flyte SDK's own `flyte-mcp` server (`flyte[mcp]==2.12.0`) in the `flyte-mcp`
namespace, read-only by default, reaching Flyte in-cluster without credentials. It is served on its own tailnet host
(`tailscale.mcp_hostname`) in tailscale mode, and on the Flyte host under `/flyte-mcp` when OAuth is on (behind the
same middlewares). The search tool group is left out because it clones git repositories at start-up. The pod installs
the SDK with `uv` when it starts: that avoids building an image, at the cost of a slower start and a dependency on
PyPI being reachable from the cluster (nodes have Cloud NAT egress). `mcp.image` can be replaced, but whatever image
you use must provide `uv` and Python 3.12. The default image is pinned by digest. The SDK's server binds `127.0.0.1`
and has no `--host` option, so the pod runs a small ConfigMap-mounted script (`files/mcp-serve.py`) that makes uvicorn
default to `0.0.0.0` and then calls the SDK's own entry point. With OAuth on there is no tailnet Ingress for MCP: it is
reachable only through the Traefik route on the Flyte host.

**GPU** (`gpu_node_pool.enabled`): GKE taints GPU nodes `nvidia.com/gpu`, installs the driver
(`gpu_driver_version = "DEFAULT"`) and runs the device plugin, so `helm/` installs nothing; Flyte's resource tolerations
tolerate the taint whatever its value. The accelerator type must exist in every zone used.

## Spot nodes and graceful shutdown

Every pool can run on Spot VMs, **including the system pool**, which runs Flyte's control plane. Spot is the cheaper
path and the default is on-demand: `system_node_pool = { spot = true }`, `worker_node_pool = { enabled = true, spot =
true }` (and `gpu_node_pool = { enabled = true, spot = true }` if you want GPUs), as in
[`examples/gcp/infra/spot.tfvars`](../examples/gcp/infra/spot.tfvars), which leaves GPUs out and also goes zonal, on one
small node (The cheapest install). The trade-off is the owner's deliberate choice and nothing here works around it:
Google can reclaim a Spot VM at any time, and when it reclaims a system node the pods on it (Flyte, Traefik,
oauth2-proxy, the add-ons) are gone until Kubernetes reschedules them on another node, so with every pool on Spot the
control plane can be down, and Flyte briefly unreachable, until a replacement is ready. Recovery relies on Kubernetes
and Flyte being durable: Flyte's state is in Cloud SQL and GCS, not on the node, and the pods come back when the
replacement node is ready.

On a pool with `spot = true`, `spot_shutdown_grace_period` turns on GKE's node graceful shutdown: on preemption the
kubelet gets `total_seconds` to stop pods, the last `critical_pods_seconds` of them reserved for critical pods. The
default is 120 and 15. The rules GKE applies, which the validation enforces: the total is 30 or 120 (0 means off, which
is `null` here), the critical-pods value is 0 to 120 and below the total, and it is valid only on Spot (or preemptible)
pools, so pools without `spot` get none of it. It needs a control plane at or above **1.35.0-gke.1171000**: the default
`kubernetes_version` is `1.35`, and a validation rejects spot pools with the grace period on a minor below 1.35 (it
sees the minor only, so confirm your channel's 1.35 patch is at or above that build). On an older control plane set
`spot_shutdown_grace_period = null`. Changing it re-creates the nodes of the spot pools.

**Not on the system pool.** The system pool never gets these settings, even with `spot = true`. The GKE module copies
the first pool's kubelet settings, but not its `spot` flag, into the default node pool it creates with the cluster and
then deletes, and GKE rejects the cluster: `Shutdown_grace_period_seconds or shutdown_grace_period_critical_pod_seconds
are only supported on spot/preemptable nodes`. A reclaimed system node therefore gets GKE's default shutdown handling;
the worker, GPU and sandbox pools, where tasks run, keep the grace period.

One gotcha handled in the shared `main.tf`: as soon as either shutdown key is set, the GKE module adds a kubelet
configuration block whose `cpu_manager_policy` defaults to `static`, which would pin CPUs on every node of the pool.
`main.tf` passes `none` (GKE's own default) explicitly, so setting the grace period changes nothing else.

### The cheapest install

[`examples/gcp/infra/spot.tfvars`](../examples/gcp/infra/spot.tfvars) and
[`examples/gcp/helm/spot.tfvars`](../examples/gcp/helm/spot.tfvars) are the lowest monthly bill this stack can produce,
for one person who accepts Spot preemptions. It is opt-in: the defaults stay regional, three zones, `e2-standard-4`
system nodes and `db-custom-1-3840`. Each choice, and why it is the cheapest that runs `flyte-binary` and a small
workflow:

- **`region = "us-central1"`**: every price below is for Iowa. Other regions differ.
- **`regional = false`**: GKE charges $0.10 per cluster per hour, and its free tier credits $74.40 a month per billing
  account, "equivalent to one free Autopilot or zonal Standard cluster per month" and applied "only to zonal and
  Autopilot clusters" ([GKE pricing](https://cloud.google.com/kubernetes-engine/pricing)). So one zonal cluster's fee is
  $0 and a regional one pays $73 a month. The condition is real: it is one zonal cluster per billing account, and a
  second one in the account pays the fee.
- **System pool `e2-medium`, one Spot node, `disk_size_gb = 30`**: `e2-medium` is the shared-core type with 4 GB
  ([general-purpose machines](https://cloud.google.com/compute/docs/general-purpose-machines)); GKE reserves 1060
  millicores on shared-core E2 types, leaving about 940m allocatable, and 25% of the first 4 GiB plus 100 MiB of memory,
  leaving about 2.9 GiB ([node sizes](https://cloud.google.com/kubernetes-engine/docs/concepts/plan-node-sizes)). The
  `flyte-binary` chart v2.0.51 sets no resource requests or limits on the deployment (the values suggest 1 CPU and 1Gi
  in a comment: [values.yaml](https://github.com/flyteorg/flyte/blob/v2.0.51/charts/flyte-binary/values.yaml)), so it
  schedules on that node; GKE's own pods take most of the CPU, which is why tasks go to the worker pool. `e2-small`
  would have about 1.4 GiB allocatable by the same formula, short of the chart's own 1Gi suggestion once GKE's pods are
  counted. **Not measured on a live cluster**: this is arithmetic on the cited numbers, and nothing here was applied.
- **Worker pool `e2-standard-2` on Spot, `max_nodes_per_zone = 2`, `disk_size_gb = 50`**: it scales from zero, so it
  costs nothing while no task runs, and a task is retried by Flyte if its node is reclaimed. `e2-standard-2` is the
  smallest E2 type with dedicated rather than shared-core vCPUs (2 vCPU, 8 GB; [general-purpose
  machines](https://cloud.google.com/compute/docs/general-purpose-machines)): GKE reserves 6% of the first core and 1%
  of the second, about 70m, so about 1930m of CPU and about 6 GiB of memory are allocatable by the formula above ([node
  sizes](https://cloud.google.com/kubernetes-engine/docs/concepts/plan-node-sizes)), against about 940m on `e2-medium`,
  which also sustains only one vCPU in total. The `flyte-binary` chart v2.0.51 sets no default task resource requests or
  limits ([values.yaml](https://github.com/flyteorg/flyte/blob/v2.0.51/charts/flyte-binary/values.yaml)), so what a task
  needs is the user's to decide; a small workflow would likely also run on an `e2-medium` worker at $0.020106/h instead
  of $0.040212/h — set `worker_node_pool.machine_type = "e2-medium"` to try it; the idle estimate is the same either
  way. **Not measured**: no task was run on either type. `max_nodes_per_zone = 2` caps the bill at two nodes and is a
  choice, not a measurement; 50 GB is sized under Boot disk sizes.
- **`database = { tier = "db-f1-micro", disk_size_gb = 10 }`**: the smallest Cloud SQL tier, 0.6 GB. Cloud SQL's
  default `max_connections` is 25 for it ([flags](https://cloud.google.com/sql/docs/postgres/flags)), so the Flyte
  connection pool is capped at 15 open connections (the `database_max_connections` output, minus 10 kept back).
- **Tailscale exposure**: no load balancer, so no forwarding rule to pay for.

**Boot disk sizes.** The system node's images were measured on 2026-11-24 from the registries' manifests and layer blobs
(linux/amd64; compressed is the sum of the layer sizes, unpacked is the layers decompressed):

| Image | What pulls it | Compressed | Unpacked |
| --- | --- | --- | --- |
| `ghcr.io/flyteorg/flyte-binary-v2:latest` | the `flyte-binary` deployment (the chart's default tag) | 171.4 MB | 424.7 MB |
| `ghcr.io/unionai-oss/flyteconsole-v2` at the digest pinned in `helm/flyte.tf` | the console | 101.7 MB | 321.9 MB |
| `postgres:15-alpine` | the chart's wait-for-db init container | 115.4 MB | 295.2 MB |
| `tailscale/k8s-operator:v1.104.2` | the Tailscale operator | 42.5 MB | 84.1 MB |
| `tailscale/tailscale:v1.104.2` | the ingress proxy ([chart values](https://github.com/tailscale/tailscale/blob/v1.104.2/cmd/k8s-operator/deploy/chart/values.yaml): the default tag is the chart's `appVersion`, assumed here to be the chart's version) | 63.7 MB | 118.6 MB |
| Total | | 494.7 MB | 1,244.5 MB |

That is about 1.25 GB unpacked, plus up to 0.5 GB of compressed blobs while a pull is in progress. GKE holds back 10% of
the boot disk for eviction and `min(50%, 6 GiB + 35%, 100 GiB)` of it for the system, and the rest is allocatable to
pods ([node sizes](https://cloud.google.com/kubernetes-engine/docs/concepts/plan-node-sizes)): on 30 GB that is about 12
GB, on the worker's 50 GB about 20 GB. The node OS and GKE's own system images were **not** measured (they depend on the
GKE version): 30 GB leaves about 28 GB beyond the 1.75 GB above for them, logs and the node's writable layers. 20 GB
would save $0.40 a month and was left out for the thinner margin. The worker's disk holds the task's image, which is the
user's and not measured; 50 GB gives a task about 20 GB of scratch space, and costs $0.0027 an hour while the node
exists. The default is 100 GB ($4 a month per node, whether or not it is used).

**Monthly estimate**, 730 hours, us-central1 (Iowa), prices as read on 2026-12-14, nothing running on the workers:

| Item | Unit price | Quantity | Monthly | Source |
| --- | --- | --- | --- | --- |
| GKE cluster fee, zonal | $0.10/h = $73.00, less the $74.40 free-tier credit (one zonal cluster per billing account) | 1 | $0.00 | [GKE pricing](https://cloud.google.com/kubernetes-engine/pricing). Regional would be $73.00 |
| System node, `e2-medium` Spot | $0.020106/h, **derived** | 730 h | $14.68 | Solved from the Spot `e2-standard-2` ($0.040212/h) and `e2-highcpu-2` ($0.029688/h) rows, [Spot VM pricing](https://cloud.google.com/spot-vms/pricing): $0.01309 per vCPU-hour and $0.001754 per GB-hour, times the 1 vCPU of sustained CPU and 4 GB of `e2-medium` ([machines](https://cloud.google.com/compute/docs/general-purpose-machines)). Confirm in the console or the pricing calculator: shared-core types are not in the page's text |
| System node boot disk, `pd-standard` | $0.04/GB-month | 30 GB | $1.20 | [Disk pricing](https://cloud.google.com/compute/disks-image-pricing); `pd-standard` is the GKE module's default disk type (`modules/beta-private-cluster/cluster.tf`, 47.0.0) |
| Worker pool, idle | $0 | 0 nodes | $0.00 | Scales from zero |
| Cloud SQL `db-f1-micro` | $0.0105/h | 730 h | $7.67 | [Cloud SQL pricing](https://cloud.google.com/sql/pricing) |
| Cloud SQL SSD storage | $0.17/GB-month | 10 GB | $1.70 | same |
| Cloud SQL backups (`backup_configuration` is enabled in `infra/flyte.tf`) | $0.08/GB-month | 1 GB, assumed (a small Flyte database) | $0.08 | same |
| Cloud NAT gateway | $0.0014/VM-hour (up to 32 VMs) | 1 VM, 730 h | $1.02 | [Cloud NAT pricing](https://cloud.google.com/nat/pricing) |
| Cloud NAT external IP | $0.005/h | 1 IP, 730 h | $3.65 | same |
| Cloud NAT data processing | $0.045/GiB | 10 GiB, assumed: the first image pulls (about 0.5 GB compressed), pulls after a Spot replacement, and the tailnet control traffic | $0.45 | same |
| Load balancer | none on the tailnet | 0 | $0.00 | Public mode adds one regional forwarding rule, $0.025/h for the first five = $18.25 a month, plus $0.008/GiB processed ([VPC network pricing](https://cloud.google.com/vpc/network-pricing)); addresses on forwarding rules are free |
| Cloud Storage, standard | $0.02/GB-month | 1 GB, assumed | $0.02 | [Cloud Storage pricing](https://cloud.google.com/storage/pricing) |
| Cloud Logging | $0.50/GiB after 50 GiB per project per month | assumed under 50 GiB | $0.00 | [Cloud Logging pricing](https://cloud.google.com/stackdriver/pricing) |
| **Total, idle** | | | **$30.47** | The sum of the rows above |

While tasks run, each worker node adds $0.0444 an hour: the `e2-standard-2` Spot rate of $0.040212/h ([Spot VM
pricing](https://cloud.google.com/spot-vms/pricing)), its 50 GB `pd-standard` disk at $0.04/730 = $0.0027/h and the NAT
gateway's $0.0014/h. Two nodes for ten hours a month are about $0.89.

Prices are as read on 2026-12-14. Spot prices are "dynamic and subject to change up to once per day", other regions
differ, and egress to the internet is **not** included. The tests and fixtures do not price anything: the numbers above
are read from the pricing pages and are not checked by any run.

**For comparison**, the default (regional, three `e2-standard-4` nodes, `db-custom-1-3840`) costs about **$319** a month
by the same method, with the nodes priced on Spot because that is the rate that could be cited: $73.00 for the regional
cluster fee, 3 × $0.080424/h × 730 h = $176.13 for the nodes ([Spot VM
pricing](https://cloud.google.com/spot-vms/pricing)), 3 × 100 GB `pd-standard` = $12.00, about $49 for
`db-custom-1-3840` ([Cloud SQL pricing](https://cloud.google.com/sql/pricing), derived from its per-vCPU and per-GB
rates; confirm in the calculator), $1.70 of SSD and $0.08 of backups, $3.07 for three NAT VMs, $3.65 for the NAT IP,
$0.45 of NAT data and $0.02 of storage. On-demand nodes cost more; that rate was not retrievable as text and is not
priced here.

**What you give up for it:**

- **Zonal control plane.** The SLA is 99.5% instead of 99.95% for a regional cluster, and "for zonal clusters, the
  control plane is unavailable while it is being upgraded"
  ([cluster upgrades](https://cloud.google.com/kubernetes-engine/docs/concepts/cluster-upgrades)): the Kubernetes API,
  and so `kubectl` and `helm`, is down during every control-plane upgrade.
- **One Spot node.** When Google reclaims the system node, Flyte, the console and the Tailscale proxy are down until GKE
  replaces the node and the pods start, which includes pulling the images again. Runs in progress on workers continue
  and are retried by Flyte if their own node goes.
- **Shared-core CPU.** `e2-medium` sustains one vCPU of CPU time, as two vCPUs at 50% each
  ([general-purpose machines](https://cloud.google.com/compute/docs/general-purpose-machines)); a busy `flyte-binary`
  or a burst of control-plane work can be throttled.
- **`db-f1-micro` is for test and development.** "Shared CPU machine types (db-f1-micro and db-g1-small) are not covered
  by the Cloud SQL SLA" ([Cloud SQL pricing](https://cloud.google.com/sql/pricing)), it has 0.6 GB of memory and 25
  connections in all, and Flyte gets a pool of 15.

### The agent factory cluster

[`examples/gcp/infra/factory.tfvars`](../examples/gcp/infra/factory.tfvars) and
[`examples/gcp/helm/factory.tfvars`](../examples/gcp/helm/factory.tfvars) are the cluster the agent factory runs on: the
cheapest path's zonal cluster and tailnet, with every pool on Spot, and what the factory adds (Agent factory bucket,
Sandbox node pools, NetworkPolicy enforcement). It is an example, not a default: it has a larger system node than
`spot.tfvars` because the factory's long-lived pods and the Kata installer's DaemonSet do not fit beside GKE's own on a
shared-core one.

| Setting | Value | Why |
| --- | --- | --- |
| Cluster | zonal, `us-central1`, `enable_dataplane_v2`, `OPTIMIZE_UTILIZATION` | The free-tier control plane; NetworkPolicy enforced; idle Spot nodes removed sooner |
| System pool | one `e2-standard-4` Spot node, 50 GB | 4 vCPU and 16 GB: Flyte, the Tailscale operator and the Kata DaemonSet fit with room. `e2-medium` (spot.tfvars) is shared-core and was sized for Flyte alone |
| Worker pool | `e2-standard-4` Spot, `max_nodes_per_zone = 4`, 50 GB | Sized for the factory's child actions, which each ask for about 1-2 CPU and 1-8 Gi: one node (about 3.9 vCPU allocatable) holds about three, so four nodes are about a dozen at once. This is the spot pool max to tune: it is the ceiling on what the pool can cost |
| `gvisor-pool` / `microvm-pool` | `c3d-standard-4` / `n2-standard-4`, Spot, one node each at most | Sandbox node pools |
| Database | `db-f1-micro`, 10 GB | The factory is one person's; as in spot.tfvars |

**Monthly estimate**, 730 hours, us-central1, prices as of 2026-12 from the sources of The cheapest install (pricing
pages: [Spot VM](https://cloud.google.com/spot-vms/pricing), [disk](https://cloud.google.com/compute/disks-image-pricing),
[Cloud SQL](https://cloud.google.com/sql/pricing), [Cloud NAT](https://cloud.google.com/nat/pricing)). Idle means the
worker and sandbox pools are at zero nodes:

| Item | Unit price | Monthly |
| --- | --- | --- |
| The cheapest path's idle total, from above | | $30.47 |
| less its `e2-medium` Spot node and 30 GB disk | $14.68 + $1.20 | −$15.88 |
| plus the system node, `e2-standard-4` Spot | $0.080424/h × 730 h | $58.71 |
| plus its 50 GB `pd-standard` disk | $0.04/GB-month | $2.00 |
| The factory bucket | $0.02/GB-month, 1 GB assumed | $0.02 |
| Dataplane V2, the worker and sandbox pools at zero nodes | no charge listed, $0 | $0.00 |
| **Total, idle** | | **$75.32** |

While the pools run, add per node and hour: worker $0.0845 (Spot $0.080424, disk $0.0027, NAT $0.0014), `gvisor-pool`
$0.0540 and `microvm-pool` $0.1248 (Sandbox node pools). Four workers for ten hours a month are about $3.38; one
`gvisor-pool` node for the whole month is $39.44 and one `microvm-pool` node $91.08. The ceiling is every pool at its
maximum all month: 4 workers ($61.73 each, with their NAT VMs) + 1 + 1 sandbox nodes + the idle total = $75.32 + $246.92
+ $39.44 + $91.08 = about **$453**. Spot prices are dynamic and are not checked by any run; egress is not included.

## Agent factory bucket

Off by default. `enable_factory_bucket = true` creates, in `infra/factory_bucket.tf`, what the
[agent factory](https://github.com/unionai-oss/flyte-agent-factory) needs for `[state] backend = "bucket"`, following
the GCP section of its `docs/terraform-factory-bucket.md`:

- A GCS bucket **separate from Flyte's** (`<name>-factory-<suffix>`, or `factory_bucket.name`): versioned, uniform
  access, public access prevented, Google-managed keys (or the CMEK key `factory_bucket.kms_key_name`). Noncurrent
  versions expire after `factory_bucket.noncurrent_days` (30) and `audit/` objects after `audit_days` (30). The engine
  uses the bucket root: `state/`, `audit/`, `browser/`.
- Two Google service accounts, `<name>-factory` and `<name>-browser`, bound by Workload Identity to the Kubernetes
  service accounts `flyte/flyte-factory` and `flyte/factory-browser` (names in `factory_bucket`), which `helm/` creates
  and annotates. Neither is the backend or task account (the validation requires four distinct names), so Flyte's pods
  have no access to this bucket: nothing grants it, and the bucket has no other member.
- The factory account has `objectAdmin` on the bucket conditioned to `state/` and `audit/`; the browser account has
  `objectUser` conditioned to `browser/`. Both are conditional bindings on a bucket with uniform access.
- Listing is its own grant, because `storage.objects.list` is checked against the bucket and not an object, so a
  condition on the object name never matches it: a custom role with that one permission (`<name>_factory_list_<suffix>`)
  for both accounts. They can therefore see every object **name** in the bucket, never contents. Keep secrets out of
  object names. `legacyBucketReader` is not granted, since it would list names too.

Only those conditional allow bindings separate the prefixes, so anyone with a project-wide object role (Owner, for
example) can read `browser/`. An IAM deny policy closes that gap without changing the factory's layout: bind a tag to
this bucket and deny the `storage.objects.*` permissions conditioned on it (`resource.matchTag`), exempting the factory
and browser accounts and your break-glass principals. Deny conditions accept only resource-tag functions, so a deny
cannot be scoped to an object prefix: keeping the *factory* account out of `browser/` by policy would need a separate
bucket. Creating any deny policy needs `roles/iam.denyAdmin`, which Google grants only at the organization level and
which Owner does not include, so none is built in here.

Outputs for the factory's bootstrap (`ops/bootstrap.py --terraform-dir`, or `terraform -chdir=gcp/infra output -raw
factory_bucket`): `factory_bucket` (`gs://<bucket>`, no path prefix), `factory_bucket_region`,
`factory_bucket_endpoint` (empty: GCS has no S3-compatible endpoint), `factory_service_account_email`,
`browser_service_account_email` and `factory_service_accounts` (the Kubernetes names to run the slots and the browser
app under). All are null when the bucket is off.

What the doc leaves to you, and this folder does not do:

- With `kms_key_name`, the Cloud Storage service agent of the project needs `roles/cloudkms.cryptoKeyEncrypterDecrypter`
  on the key, and the key must be in a location the bucket can use. Grant it where the key is managed.
- Running the factory's pods and browser apps under the two Kubernetes service accounts is the factory's own
  configuration (`[state] factory_service_account` and `browser_service_account`), not part of this deployment.
- The AWS-only parts of the doc (bucket policy, KMS grants for roles, S3 conditional writes) do not apply: GCS uses
  generation preconditions, which every bucket supports.

## Upgrading

Moving to this version from one that used the non-beta GKE module (`.../modules/private-cluster`) is **a rebuild**:
`infra/main.tf` now calls `.../modules/beta-private-cluster` at the same version (`47.0.0`), which is the only variant
with the GKE Sandbox node pool setting, and its resources have different addresses in the state. Destroy, then apply
(Destroy, then Apply); there are no `moved` blocks. Dataplane V2 (`enable_dataplane_v2`) is also fixed at cluster
creation, so an existing cluster cannot gain it without being re-created.

## Sandbox node pools

Two optional node pools run the agent factory's sealed sub-agents as pods of their own, with no secrets, with egress
denied by a NetworkPolicy (NetworkPolicy enforcement, below) and with a stronger boundary than a container's: a
user-space kernel (gVisor) or a virtual machine (Kata Containers). Both are off by default, scale from zero, and are
**always Spot**: there is no option, because they only run short, retried work, and an idle pool costs nothing.

| | `gvisor_node_pool` | `microvm_node_pool` |
| --- | --- | --- |
| Pool name | `gvisor-pool` | `microvm-pool` |
| Defaults | `c3d-standard-4`, 50 GB, `max_nodes_per_zone = 1` | `n2-standard-4`, 50 GB, `max_nodes_per_zone = 1` |
| Boundary | gVisor, GKE Sandbox | Kata Containers on Cloud Hypervisor, installed by `helm/` |
| Node image | `COS_CONTAINERD` (GKE Sandbox needs it) | `UBUNTU_CONTAINERD` |
| Taint | `sandbox.gke.io/runtime=gvisor:NoSchedule`, set by GKE | `sandbox.flyte.org/runtime=kata:NoSchedule`, set by this root (with the same label) |
| RuntimeClass | `gvisor`, created by GKE | `kata-clh`, created by `helm/` |
| Pod asks for | `runtimeClassName: gvisor` | `runtimeClassName: kata-clh` |

**How a pod lands on a pool.** Both RuntimeClasses carry a `scheduling` block, so a pod that names one gets the pool's
node selector and toleration added and needs none of its own: GKE's `gvisor` RuntimeClass does it for GKE's taint ("GKE
automatically applies a node affinity and a toleration to the Pod", [GKE Sandbox how-to](https://cloud.google.com/kubernetes-engine/docs/how-to/sandbox-pods)),
and the `kata-clh` one that `helm/` creates carries this root's. This root puts no taint of its own on `gvisor-pool`: GKE's
is the only one, and a second would only drift from it. A pod that does not name a RuntimeClass never lands on either
pool, so ordinary tasks cannot reach them by accident. Pods in the pools are Spot pods: expect the node to be reclaimed
(Spot nodes and graceful shutdown), and have the factory retry.

```yaml
spec:
  runtimeClassName: gvisor   # or: kata-clh
  automountServiceAccountToken: false
  containers:
    - name: sealed
      image: <your image>
      resources:
        limits: { cpu: "1", memory: 2Gi }   # gVisor enforces limits only when every container sets them
```

`helm/` outputs `sandbox_runtime_classes` (`{ gvisor = "gvisor", microvm = "kata-clh" }`, null for a pool that does not
exist) so the factory can read the names instead of hard-coding them.

**What `helm/` installs for the microVM pool.** When `infra/`'s `sandbox_runtimes` output says the pool exists,
`helm/main.tf` installs the upstream [`kata-deploy` chart](https://github.com/kata-containers/kata-containers/tree/4.4.0/tools/packaging/kata-deploy/helm-chart/kata-deploy)
(`oci://ghcr.io/kata-containers/kata-deploy-charts/kata-deploy`, version `4.4.0`, the [release of
2026-11-17](https://github.com/kata-containers/kata-containers/releases/tag/4.4.0)) into `kube-system`, and a
`RuntimeClass` named `kata-clh`. The chart runs as a DaemonSet (its default install Jobs run only at install, and this pool
scales from zero), restricted to the pool by node selector and toleration, with one shim, Cloud Hypervisor on Kata's Rust runtime (`clh-runtime-rs`, handler `kata-clh-runtime-rs`).
The chart's own RuntimeClass is switched off: its `scheduling` block can carry a node selector but no toleration, and
the pool is tainted. The replacement is a `kubernetes_manifest` (the `kubernetes_runtime_class_v1` resource has no
`scheduling` or `overhead` argument), with the chart's own pod overhead for Cloud Hypervisor (250m CPU, 130Mi). It selects only on
the pool's label `sandbox.flyte.org/runtime=kata`, not on the `katacontainers.io/kata-runtime=true` label the chart's
RuntimeClass uses: kata-deploy sets that one only on a running node, so the autoscaler, which reads labels from the
pool's template, would never scale a pool at zero up for it (this happened in a live test).
A pod that reaches a fresh node before kata-deploy has installed the shim waits in `ContainerCreating` while the kubelet
retries, then starts.

**Why Cloud Hypervisor, and not QEMU or Firecracker.** Cloud Hypervisor is the VMM GKE's own `microvm` sandbox type
runs (`kata-clh`), so a pod sees the same kind of boundary it would on GKE's native type, and the switch later changes
nothing a task depends on. It runs on Kata's Rust runtime, `runtime-rs`, because the kata-deploy 4.4.0 chart marks the
Go runtime deprecated: still supported, no new features. Firecracker (`kata-fc`) is not used:

- it does no filesystem sharing, so every container image has to reach the guest as a block device, through
  containerd's `devmapper` snapshotter on a thin pool ([Kata with Firecracker](https://github.com/kata-containers/kata-containers/blob/4.4.0/docs/how-to/how-to-use-kata-containers-with-firecracker.md))
  that kata-deploy does not set up (the chart's own `try-kata-fc.values.yaml` says so) and GKE's node images do not have;
- its CRI support is partial: what a pod gets through a shared filesystem (ConfigMap, Secret and `emptyDir` volumes
  updated in place) has no path into a Firecracker guest;
- `kata-fc` exists only on the deprecated Go runtime.

QEMU would work too, but it is a larger VMM with a larger per-pod overhead (320Mi against 130Mi) and is not what GKE's
type runs.

**Follow-up: GKE's native microVM sandbox.** GKE has its own `microvm` sandbox type (RuntimeClass `microvm`), managed by
GKE like gVisor, with no installer on the nodes. `terraform-google-modules/kubernetes-engine` 47.0.0 can set only the
`gvisor` sandbox type, so this root installs Kata itself. Once the module can set `microvm`, the pool should switch to
it and `helm/` should stop installing kata-deploy; the `kata-clh` name does not collide with `microvm`, so both can exist
during the move.

**Restrictions that are encoded.**

- gVisor needs `COS_CONTAINERD` and a Standard cluster with at least one non-sandbox node pool holding a node; the
  system pool is that, and `system_node_pool.node_count` must stay at 1 or more ([GKE Sandbox restrictions](https://cloud.google.com/kubernetes-engine/docs/concepts/sandbox-pods)).
- Both pools' boot disks are `pd-balanced`, not the module's default `pd-standard`: C3D does not offer `pd-standard`,
  and the newer series (C4, N4, C4D, C4A, N4D, N4A, A4, X4) offer only Hyperdisk, so `gvisor_node_pool.machine_type` in
  those is rejected with a message. `microvm_node_pool.machine_type` is limited to the Intel series that support nested
  virtualization and `pd-balanced`: `n1`, `n2`, `c2`, `c3`, `m1`, `m2`, `m3`. E2, AMD (`n2d`, `c3d`) and Arm VMs cannot
  use nested virtualization ([nested virtualization](https://cloud.google.com/compute/docs/instances/nested-virtualization/overview);
  N4D is the one AMD exception and is Hyperdisk-only, so it is out here as well).
- microVM nodes are Ubuntu because Kata's installer writes into the host's containerd configuration and installs the
  runtime under the host's filesystem, and COS's root filesystem is read-only.
- No GPUs or TPUs in either pool, and none of them host-network, privileged or `port-forward` workloads (the GKE
  Sandbox restrictions page lists them). Container-level memory metrics do not exist for sandboxed pods.
- The Spot graceful-shutdown settings (`spot_shutdown_grace_period`) apply to both pools like any Spot pool; the
  documentation names no incompatibility with GKE Sandbox or nested virtualization, and GKE accepted them on both pools
  in a live apply (pods then ran on both). A reclaim of a sandbox node has not been observed.
- A sandboxed pod can still reach the node's metadata server: with Workload Identity on, add a NetworkPolicy that
  denies egress to `169.254.169.254/32`, or a default-deny egress policy (NetworkPolicy enforcement, below), so the pod
  cannot fetch the credentials of the Kubernetes service account it runs as.

**Not used: the Agent Sandbox addon.** GKE has an `agent_sandbox_config` cluster addon (the module's
`agent_sandbox_enabled`). It is a managed controller for stateful, singleton sandbox pods with their own API objects.
The factory already creates its sealed pods itself, one per child action, so this stack gives it only the isolation
boundary and the capacity (the two pools) and leaves the lifecycle to the factory.

**Cost.** Idle at zero nodes, a pool costs **$0**. One node for a month (730 hours, us-central1, prices as of 2026-12
from [Spot VM pricing](https://cloud.google.com/spot-vms/pricing) and [disk pricing](https://cloud.google.com/compute/disks-image-pricing),
Spot prices change up to once a day), with its 50 GB `pd-balanced` disk at $0.10/GB-month and a Cloud NAT VM at
$0.0014/h ([Cloud NAT pricing](https://cloud.google.com/nat/pricing)):

| Pool | Spot rate | Node, 730 h | Disk, 50 GB | NAT VM | One node, a month | Per hour while running |
| --- | --- | --- | --- | --- | --- | --- |
| `gvisor-pool`, `c3d-standard-4` | $0.045776/h | $33.42 | $5.00 | $1.02 | **$39.44** | $0.0540 |
| `microvm-pool`, `n2-standard-4` | $0.116512/h | $85.05 | $5.00 | $1.02 | **$91.08** | $0.1248 |

## NetworkPolicy enforcement (Dataplane V2)

`enable_dataplane_v2` (default `true`) creates the cluster with Dataplane V2, GKE's Cilium-based datapath
(`datapath_provider = "ADVANCED_DATAPATH"`), which enforces Kubernetes NetworkPolicy itself. The Calico addon is then
off, because GKE rejects both together. The factory's sealed pods depend on this: a pod that cannot be given secrets
is only isolated if a NetworkPolicy can really deny its egress. It is fixed when the cluster is created: changing it
re-creates the cluster. With `false` the cluster keeps the legacy datapath and turns the Calico addon on instead, so
NetworkPolicy is still enforced.
`autoscaling_profile` is a separate cluster setting (`BALANCED`, or `OPTIMIZE_UTILIZATION` to remove underused Spot
nodes sooner); it does not turn node auto-provisioning on.

**Check that it is enforced.** Run this once after the apply, with `kubectl` pointed at the cluster (Apply, step 2). It
needs a node that can run a pod, which on a worker pool that scales from zero takes a minute.

```bash
kubectl create namespace netpol-check

# 1. Allowed: no policy yet, so the pod reaches the internet.
kubectl -n netpol-check run probe --image=busybox:1.37 --restart=Never --command -- sleep 3600
kubectl -n netpol-check wait --for=condition=Ready pod/probe --timeout=300s
kubectl -n netpol-check exec probe -- wget -q -O /dev/null -T 5 https://example.com && echo "egress allowed (expected)"

# 2. Deny all egress from every pod in the namespace.
kubectl -n netpol-check apply -f - <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-egress
spec:
  podSelector: {}
  policyTypes: [Egress]
YAML
sleep 5
kubectl -n netpol-check exec probe -- wget -q -O /dev/null -T 5 https://example.com || echo "egress denied (expected)"

# 3. The DNS-allow variant: names resolve again, but a connection to the internet is still denied.
kubectl -n netpol-check apply -f - <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns-egress
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
      ports:
        - { protocol: UDP, port: 53 }
        - { protocol: TCP, port: 53 }
YAML
sleep 5
kubectl -n netpol-check exec probe -- nslookup example.com && echo "DNS allowed (expected)"
kubectl -n netpol-check exec probe -- wget -q -O /dev/null -T 5 https://example.com || echo "egress still denied (expected)"

# Clean up.
kubectl delete namespace netpol-check
```

Step 1 prints `egress allowed (expected)`; steps 2 and 3 print the `denied` lines. If step 2 still succeeds the policy is
not enforced: confirm the cluster is a Dataplane V2 one with
`gcloud container clusters describe <name> --format='value(networkConfig.datapathProvider)'` (`ADVANCED_DATAPATH`).
A sealed pod also needs egress to the Flyte endpoint it reports to, which a real policy has to allow by address.

## Not covered, and why

- **Browser sign-in for the SDK and CLI behind OAuth.** Google issues every OAuth client a secret and its token
  endpoint expects it, even for installed apps, so the SDK's secretless public-client PKCE flow (`authType: Pkce`, which
  the AWS and Azure folders configure) cannot work, and `runs.authMetadata` is left out. With OAuth on, browsers use the
  console, and `flyte_config` is a plain endpoint. Programmatic access needs an in-cluster caller (no credentials), the
  tailnet without OAuth, or an extension: have the SDK send a Google ID token whose audience is the OAuth client
  (oauth2-proxy accepts it with `--skip-jwt-bearer-tokens`, and extra audiences go in `extraArgs` of `helm/oauth.tf`)
  and advertise a sign-in in the values template's `flyte-core-components.runs.authMetadata`.
- **A container registry for task images.** Nothing is created. To pull images from Artifact Registry, grant
  `roles/artifactregistry.reader` to the `node_service_account_email` output on your repository, and give task
  pods that push images their own Workload Identity.
- **Automatic DNS**: the public hostname's record is yours (any DNS provider).
- **Verifying the database certificate** (`sslmode=verify-full`): the connection is encrypted (`sslmode=require`, and
  the instance refuses plain connections) but the server certificate is not checked, because that needs the Cloud SQL CA
  mounted into the Flyte pod, which the chart cannot do without extra volumes. The instance has no public IP.
- **Database high availability and backups beyond the defaults**: zonal, with Cloud SQL's automated daily backups
  (point-in-time recovery off). Set `database.availability_type = "REGIONAL"` for a standby.
- **Customer-managed encryption** of the Flyte bucket and the database, **VPC Service Controls**, a private control
  plane endpoint (`enable_private_endpoint` stays off; the public endpoint is limited by `master_authorized_networks`)
  and Binary Authorization.
- **Emptying buckets on destroy** (Destroy): no `force_destroy`; the steps are documented, not automated.
- **Flyte's own authorization**: Flyte 2 attributes runs to the identity headers; it does not enforce per-user policy.
- **Upgrades in place** across changes that replace the cluster, network or database (above): tear down and rebuild.

## Differences from the sibling repo

The sibling `terraform-union-dataplane/gcp` deploys the Union dataplane on the same base, with the same two roots:
`infra/main.tf` and `helm/main.tf` are byte-identical, and so is `infra/tests/base.tftest.hcl`.

### infra

Here and not there:

- `flyte.tf`, `exposure.tf`, `oauth.tf`, `factory_bucket.tf`: the Flyte product layer, the exposure mode, the Google
  identity settings and the optional factory bucket (CONVENTIONS sections 6 and 7).
- `tests/flyte.tftest.hcl`, `tests/exposure.tftest.hcl`, `tests/oauth.tftest.hcl`, `tests/tailscale.tftest.hcl`,
  `tests/factory_bucket.tftest.hcl`: their tests.
- Variables `database`, `enable_factory_bucket`, `enable_oauth`, `enable_tailscale`, `exposure`, `factory_bucket`,
  `oauth`, `oauth_client_id`, `public` and `tailscale`: Flyte brings its own database, front door, identity, Tailscale
  add-on and factory bucket. The front-door settings live in this root, not the helm one, because the OAuth redirect URI
  needs the URL and they are validated together.
- Outputs `backend_service_account_email`, `browser_service_account_email`, `database_host`, `database_max_connections`,
  `database_name`, `database_password`, `database_username`, `factory_bucket`, `factory_bucket_endpoint`,
  `factory_bucket_region`, `factory_service_account_email`, `factory_service_accounts`, `flyte_config`, `flyte_url`,
  `oauth_callback_url`, `oauth_client_id`, `oauth_enabled`, `oauth_issuer_url`, `service_accounts`, `tailnet_domain` and
  `task_service_account_email`, and the pass-throughs `enable_factory_bucket`, `enable_tailscale`, `exposure`, `oauth`,
  `public` and `tailscale`: what the Flyte helm root reads.

Same name, different meaning or default:

- `bucket_name`: here Flyte's data bucket; there the dataplane's metadata bucket.
- `buildkit_node_pool`: off by default here (Flyte installs nothing that uses it); enabled there for Image Builder.
- `deletion_protection`: here the cluster and the Cloud SQL instance; there only the cluster.
- `system_node_pool`: `e2-medium` (shared-core) is accepted only when `regional = false`, the cheapest path; `e2-micro`,
  `e2-small`, `f1-micro` and `g1-small` are rejected, because the README's own arithmetic leaves them short of what
  flyte-binary needs next to GKE's pods; there the validation that rejects any shared-core type stays, because the Union
  data plane needs non-burstable nodes.
- `name`: defaults to `flyte` here, at most 22 characters and not ending in a hyphen; `union-dataplane` there, at most
  23 (CONVENTIONS section 3).

### helm

Here and not there:

- `flyte.tf`, `exposure.tf`, `oauth.tf`, `tailscale.tf`, `mcp.tf`: the flyte-binary release, the front door,
  oauth2-proxy and the two add-ons.
- `templates/flyte-values.yaml.tmpl`: the `flyte-binary` values.
- `files/mcp-serve.py`: the MCP server's entry script.
- `tests/flyte.tftest.hcl`, `tests/exposure.tftest.hcl`, `tests/main.tftest.hcl`, `tests/oauth.tftest.hcl`,
  `tests/tailscale.tftest.hcl`, `tests/mcp.tftest.hcl`: their tests.
- `tests/fixtures/public.json`, `tests/fixtures/tailscale.json`, `tests/fixtures/tailscale-oauth.json`,
  `tests/fixtures/spot.json`: the infra outputs of each Flyte scenario.
- Variables `enable_mcp`, `mcp`, `oauth_client_secret` and `tailscale_oauth_client_secret`: the MCP add-on, and the
  two client secrets (a secret lives in the root that uses it).
- Outputs `load_balancer_address` and `mcp_url`.
- Providers `hashicorp/random` (the cookie secret) and `hashicorp/time` (the destroy pause).

Same name, different meaning or default:

- None.

The sibling's own extras are listed in its README (`dataplane.tf`, the buckets and registry, the Union chart release,
...).
