# Public endpoint behind Google sign-in and oauth2-proxy. Create the Google OAuth client first (gcp/README.md:
# Prerequisites) and register the oauth_callback_url output as its redirect URI. After the helm apply, point a DNS
# record for the hostname at the load_balancer_address output; users are the Google accounts whose email matches oauth.
name       = "acme-flyte"
project_id = "example-project"
region     = "us-east4"

exposure = "public"

public = {
  hostname   = "flyte.example.com"
  acme_email = "admin@example.com"
}

oauth = {
  allowed_email_domains = ["example.com"]
}

# The ID of the Google OAuth client (not a secret). Its secret goes in TF_VAR_oauth_client_secret for the helm root.
oauth_client_id = "example-client-id.apps.googleusercontent.com"

# The GKE API endpoint is public (nodes are private); limit it to your own address.
master_authorized_networks = [{ cidr_block = "192.0.2.10/32", display_name = "office" }]
