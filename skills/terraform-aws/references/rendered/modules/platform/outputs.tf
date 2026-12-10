output "cluster_name" {
  value = aws_eks_cluster.eks.name
}

output "vpc_id" {
  value = local.vpc_id
}

# Give these to partners who need to allowlist your egress.
output "nat_ips" {
  value = aws_eip.nat[*].public_ip
}

output "db_endpoint" {
  value = aws_db_instance.pg.address
}

# Secrets Manager secret with the admin user and password.
output "db_secret_arn" {
  value = aws_db_instance.pg.master_user_secret[0].secret_arn
}

# Create this CNAME at your DNS provider so the certificate can be issued.
output "cert_dns_record" {
  value = [for o in flatten(aws_acm_certificate.app[*].domain_validation_options) : {
    name  = o.resource_record_name
    type  = o.resource_record_type
    value = o.resource_record_value
  }]
}
