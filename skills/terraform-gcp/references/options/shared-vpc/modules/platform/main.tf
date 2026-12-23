terraform {
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 7.0"
    }
  }
}

locals {
  # Offsets are relative to env_cidr, of any size; the comments show a /16.
  cidr = {
    nodes      = cidrsubnet(var.env_cidr, 6, 0) # x.x.0.0/22
    proxy_only = cidrsubnet(var.env_cidr, 7, 4) # x.x.8.0/23
    psa        = cidrsubnet(var.env_cidr, 4, 1) # x.x.16.0/20
    services   = cidrsubnet(var.env_cidr, 4, 2) # x.x.32.0/20
    pods       = cidrsubnet(var.env_cidr, 1, 1) # x.x.128.0/17
  }
  node_tag = "gke-${var.env}"
}

# The network lives in the Shared VPC host project, applied from network/.
locals {
  network    = "projects/${var.host_project}/global/networks/${var.env}-vpc"
  subnetwork = "projects/${var.host_project}/regions/${var.region}/subnetworks/${var.env}-gke-${var.region}"
}

resource "google_project_service" "apis" {
  for_each = toset([
    "compute.googleapis.com",
    "container.googleapis.com",
    "iam.googleapis.com",
    "servicenetworking.googleapis.com",
    "sqladmin.googleapis.com",
    "certificatemanager.googleapis.com",
  ])
  service            = each.value
  disable_on_destroy = false
}
