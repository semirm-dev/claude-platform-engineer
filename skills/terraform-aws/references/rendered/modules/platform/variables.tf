variable "env" {
  description = "Environment name, e.g. dev or prod. Starts the names of this env's resources."
  type        = string
}

variable "account" {
  description = "Account name, the start of bucket names."
  type        = string
}

variable "region" {
  description = "AWS region every env shares, e.g. eu-west-1. Everything in this env lives here."
  type        = string
}

variable "env_cidr" {
  description = "One block (/16 to /19) per env per region. The module cuts it up with cidrsubnet()."
  type        = string
}

variable "ha" {
  description = "true spreads nodes, NAT gateways over 3 zones, and gives RDS a standby and a bigger instance. false keeps everything in one zone, which is cheaper."
  type        = bool
}

variable "prod" {
  description = "true: production. Keeps database backups and logs longer."
  type        = bool
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version. Upgrade one minor version at a time, the least important env first. EKS supports each for 14 months: https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html"
  type        = string
}

variable "kubectl_cidrs" {
  description = "Where kubectl may connect from. IAM still decides who gets in; list your office or VPN ranges here to also hide the endpoint from everyone else."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "node_machine_types" {
  description = "Instance types for the app nodes. More than one only with Spot, all the same size: the autoscaler assumes equal nodes."
  type        = list(string)
}

variable "node_spot" {
  description = "true: app nodes run on Spot, cheaper but AWS can take them back at any time."
  type        = bool
}

variable "node_min" {
  description = "Fewest app nodes, across all zones, so a multiple of 3 with HA."
  type        = number
}

variable "node_max" {
  description = "Most app nodes the autoscaler may add, across all zones."
  type        = number
}

variable "domain" {
  description = "Public hostname served by the load balancer; null for an env without HTTPS."
  type        = string
  default     = null
}

variable "budget_amount" {
  description = "Monthly budget for the env in USD; alerts at 50%, 90% and 100% of it. Null for no budget."
  type        = number
  default     = null
}

variable "alert_emails" {
  description = "Get the budget alerts."
  type        = list(string)
  default     = []
}
