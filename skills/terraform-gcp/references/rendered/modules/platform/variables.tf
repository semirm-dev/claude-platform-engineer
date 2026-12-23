variable "env" {
  description = "Environment name, e.g. dev or prod. Starts the names of this env's resources."
  type        = string
}

variable "project_id" {
  description = "The env's GCP project, where its cluster and everything else lives."
  type        = string
}

variable "region" {
  description = "GCP region every env shares, e.g. europe-west1. The network, NAT, Cloud SQL and keys live here; the cluster goes where location says."
  type        = string
}

variable "location" {
  description = "Where the GKE cluster runs: the region for HA (regional cluster), else any one zone in it (zonal cluster), e.g. europe-west1-b. Changing it after the cluster exists replaces the cluster."
  type        = string
}

variable "env_cidr" {
  description = "One block (/12 to /19) per env per region. The module cuts it up with cidrsubnet()."
  type        = string
}

variable "ha" {
  description = "true gives Cloud SQL a standby in another zone and a bigger tier. The cluster's zones come from location, not from this."
  type        = bool
}

variable "prod" {
  description = "true: production. Picks the STABLE release channel, longer backups and denser flow logs."
  type        = bool
}

variable "nat_ip_count" {
  description = "Static external IPs on the Cloud NAT. Outbound traffic leaves from these, so they are what third parties allowlist."
  type        = number
}

variable "node_machine_type" {
  description = "Machine type for the app nodes, e.g. e2-standard-4."
  type        = string
}

variable "node_disk_type" {
  description = "Boot disk type for the app nodes, set by the machine family: pd-balanced, or hyperdisk-balanced for n4."
  type        = string
}

variable "node_spot" {
  description = "true: app nodes are Spot VMs, cheaper but GCP can take them back at any time. Adds on-demand system nodes and taints the Spot ones."
  type        = bool
}

variable "node_min" {
  description = "Fewest app nodes, in total across all zones."
  type        = number
}

variable "node_max" {
  description = "Most app nodes the autoscaler may add, in total across all zones."
  type        = number
}

variable "max_pods_per_node" {
  description = "Pods one node may run. GKE gives each node twice this in pod IPs, rounded up to a power of 2, so a higher cap means fewer nodes fit the pod range. Fixed once the cluster exists."
  type        = number
}

variable "domain" {
  description = "Public hostname served by the load balancer; null for an env without HTTPS."
  type        = string
  default     = null
}
