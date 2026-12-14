# Tailnet-only access without OAuth (helm/tailscale.tfvars adds the MCP server). tailnet is your MagicDNS name without
# its domain suffix.
name       = "acme-flyte"
project_id = "example-project"
region     = "us-east4"

exposure         = "tailscale"
enable_tailscale = true

tailscale = {
  tailnet         = "tail1234"
  oauth_client_id = "example-client-id"
}

# The GKE API endpoint is public (nodes are private); limit it to the address you run Terraform from.
master_authorized_networks = [{ cidr_block = "192.0.2.10/32", display_name = "office" }]
