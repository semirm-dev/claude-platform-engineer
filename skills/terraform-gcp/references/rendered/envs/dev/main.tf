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
    prefix = "platform/dev"
  }
}

provider "google" {
  project = "acme-dev"
  region  = "europe-west1"

  # Set on every resource that takes labels, so billing and inventory can filter by them.
  # Add team, cost-center, ... as your org needs.
  default_labels = {
    env        = "dev"
    platform   = "acme"
    managed-by = "terraform"
  }
}

module "platform" {
  source = "../../modules/platform"

  env               = "dev"
  project_id        = "acme-dev"
  region            = "europe-west1"
  location          = "europe-west1-b"
  env_cidr          = "10.10.0.0/19"
  ha                = false
  prod              = false
  nat_ip_count      = 1
  node_machine_type = "e2-standard-4"
  node_disk_type    = "pd-balanced"
  node_spot         = false
  node_min          = 2
  node_max          = 4
  max_pods_per_node = 64
  domain            = "app.dev.example.com"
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
