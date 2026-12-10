output "cluster_name" {
  value = google_container_cluster.gke.name
}

output "cluster_location" {
  value = google_container_cluster.gke.location
}

# Give these to partners who need to allowlist your egress.
output "nat_ips" {
  value = google_compute_address.nat[*].address
}

output "sql_private_ip" {
  value = google_sql_database_instance.pg.private_ip_address
}

output "sql_connection_name" {
  value = google_sql_database_instance.pg.connection_name
}

output "ingress_ip" {
  value = one(google_compute_global_address.ingress[*].address)
}

# Create this CNAME at your DNS provider so the certificate can be issued.
output "cert_dns_authorization" {
  value = one(google_certificate_manager_dns_authorization.app[*].dns_resource_record)
}
