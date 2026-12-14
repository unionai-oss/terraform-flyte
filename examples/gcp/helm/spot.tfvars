# Follows infra/spot.tfvars (tailnet access, so TF_VAR_tailscale_oauth_client_secret is needed). Nothing else to set.
# The helm tests plan this against the db-f1-micro fixture, which caps the database connection pool at 15.
