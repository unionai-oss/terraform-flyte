# Who may reach Flyte when OAuth is on (CONVENTIONS section 7): Google is the identity provider, and Terraform cannot
# create a Google OAuth client, so you create it in the console (README: Prerequisites) and pass its ID as
# oauth_client_id. Its secret is the helm root's oauth_client_secret. oauth2-proxy, the OIDC client behind Traefik's
# forward-auth, is in ../helm/oauth.tf. Everything is gated on local.oauth (exposure.tf).

locals {
  # Google's OIDC issuer; oauth2-proxy discovers the endpoints and signing keys from it.
  google_issuer_url = "https://accounts.google.com"

  # The redirect URI to register on the OAuth client.
  oauth_callback_url = "${local.flyte_url}/oauth2/callback"
}
