# Follows infra/factory.tfvars (tailnet access, so TF_VAR_tailscale_oauth_client_secret is needed). Nothing else to
# set: the factory's Kubernetes service accounts come from the infra root's state, and the Kata Containers runtime and its
# RuntimeClass are installed because that state says the microVM pool exists.
