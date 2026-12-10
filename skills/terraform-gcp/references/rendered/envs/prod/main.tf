terraform {
  required_version = ">= 1.6"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 7.0"
    }
  }

  backend "gcs" {
    bucket = "acme-tfstate"
    prefix = "platform/prod"
  }
}

provider "google" {
  project = "acme-prod"
  region  = "europe-west1"

  # Set on every resource that takes labels, so billing and inventory can filter by them.
  # Add team, cost-center, ... as your org needs.
  default_labels = {
    env        = "prod"
    platform   = "acme"
    managed-by = "terraform"
  }
}

module "platform" {
  source = "../../modules/platform"

  env               = "prod"
  project_id        = "acme-prod"
  region            = "europe-west1"
  location          = "europe-west1"
  env_cidr          = "10.20.0.0/18"
  ha                = true
  prod              = true
  nat_ip_count      = 2
  node_machine_type = "n2d-standard-16"
  node_disk_type    = "pd-balanced"
  node_spot         = false
  node_min          = 3
  node_max          = 6
  max_pods_per_node = 64
  domain            = "app.example.com"
}

output "cluster_name" {
  value = module.platform.cluster_name
}

output "cluster_location" {
  value = module.platform.cluster_location
}

output "nat_ips" {
  value = module.platform.nat_ips
}

output "sql_private_ip" {
  value = module.platform.sql_private_ip
}

output "sql_connection_name" {
  value = module.platform.sql_connection_name
}

output "ingress_ip" {
  value = module.platform.ingress_ip
}

output "cert_dns_authorization" {
  value = module.platform.cert_dns_authorization
}
