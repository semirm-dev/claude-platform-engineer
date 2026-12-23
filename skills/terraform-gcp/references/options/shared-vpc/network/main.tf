# The Shared VPC host project: every env's network lives here. Apply before envs/.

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
    prefix = "network"
  }
}

provider "google" {
  project = "acme-net"
  region  = "europe-west1"

  default_labels = {
    platform   = "acme"
    managed-by = "terraform"
  }
}

resource "google_project_service" "apis" {
  for_each = toset([
    "compute.googleapis.com",
    "container.googleapis.com",
    "servicenetworking.googleapis.com",
  ])
  service            = each.value
  disable_on_destroy = false
}

resource "google_compute_shared_vpc_host_project" "host" {
  project = "acme-net"

  depends_on = [google_project_service.apis]
}

module "dev" {
  source = "../modules/shared-vpc"

  env             = "dev"
  service_project = "acme-dev"
  region          = "europe-west1"
  env_cidr        = "10.10.0.0/19"
  prod            = false
  nat_ip_count    = 1

  depends_on = [google_compute_shared_vpc_host_project.host]
}

# Give these to partners who need to allowlist your egress.
output "nat_ips_dev" {
  value = module.dev.nat_ips
}

module "prod" {
  source = "../modules/shared-vpc"

  env             = "prod"
  service_project = "acme-prod"
  region          = "europe-west1"
  env_cidr        = "10.20.0.0/18"
  prod            = true
  nat_ip_count    = 2

  depends_on = [google_compute_shared_vpc_host_project.host]
}

# Give these to partners who need to allowlist your egress.
output "nat_ips_prod" {
  value = module.prod.nat_ips
}
