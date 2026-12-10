output "cluster_id" {
  value = azurerm_kubernetes_cluster.aks.id
}

# Give this to partners who need to allowlist your egress.
output "nat_ip" {
  value = azurerm_public_ip.nat.ip_address
}

output "db_endpoint" {
  value = azurerm_postgresql_flexible_server.pg.fqdn
}

# Point the env's hostname at this with a CNAME.
output "gateway_fqdn" {
  value = one(azurerm_application_load_balancer_frontend.gateway[*].fully_qualified_domain_name)
}

# What k8s/<env>/gateway.yaml (ALB_ID) and the load balancer controller need.
output "alb_id" {
  value = one(azurerm_application_load_balancer.gateway[*].id)
}

output "alb_client_id" {
  value = one(azurerm_user_assigned_identity.alb[*].client_id)
}
