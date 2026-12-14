output "load_balancer_address" {
  description = "Hostname or IP of the load balancer to point your DNS record at (public mode); null otherwise or until the address is assigned."
  value = try(coalesce(
    data.kubernetes_service_v1.traefik[0].status[0].load_balancer[0].ingress[0].hostname,
    data.kubernetes_service_v1.traefik[0].status[0].load_balancer[0].ingress[0].ip,
  ), null)
}

output "mcp_url" {
  description = "URL of the Flyte MCP server (streamable HTTP); null when enable_mcp is false."
  value = !var.enable_mcp ? null : (
    local.infra.exposure == "tailscale" && !local.oauth ? "https://${local.infra.tailscale.mcp_hostname}.${local.infra.tailnet_domain}${local.mcp_path}/mcp" : "${local.infra.flyte_url}${local.mcp_path}/mcp"
  )
}

output "sandbox_runtime_classes" {
  description = "RuntimeClass names a pod sets as runtimeClassName to run in a sandbox, null for a pool that does not exist: gvisor (GKE's own) and microvm (Kata, installed here). Each lands the pod on its pool without a toleration."
  value       = local.sandbox_runtime_classes
}
