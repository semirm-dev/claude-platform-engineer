terraform {
  required_version = ">= 1.11"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 5.0"
    }
  }

  backend "azurerm" {
    storage_account_name = "acmetfstate"
    container_name       = "tfstate"
    key                  = "platform/prod.tfstate"
    use_azuread_auth     = true
    use_cli              = true
  }
}

locals {
  subscriptions = jsondecode(file("${path.module}/../../subscriptions.json"))
}

provider "azurerm" {
  subscription_id     = local.subscriptions["acme-prod"]
  storage_use_azuread = true

  # The Azure services used here. New subscriptions have them switched off.
  resource_providers_to_register = [
    "Microsoft.Compute",
    "Microsoft.Consumption",
    "Microsoft.ContainerService",
    "Microsoft.DBforPostgreSQL",
    "Microsoft.Insights",
    "Microsoft.ManagedIdentity",
    "Microsoft.Network",
    "Microsoft.NetworkFunction",
    "Microsoft.OperationalInsights",
    "Microsoft.ServiceNetworking",
    "Microsoft.Storage",
  ]

  features {}
}

module "platform" {
  source = "../../modules/platform"

  env                = "prod"
  name               = "acme-prod"
  region             = "northeurope"
  env_cidr           = "10.20.0.0/22"
  registry_id        = "/subscriptions/${local.subscriptions["acme-ops"]}/resourceGroups/ops/providers/Microsoft.ContainerRegistry/registries/acmeimages"
  flow_logs_account  = "acmeprodflow"
  ha                 = true
  prod               = true
  kubernetes_version = "1.36"
  kubectl_cidrs      = ["203.0.113.0/24"]
  node_machine_type  = "Standard_D16as_v6"
  node_spot          = false
  node_min           = 3
  node_max           = 6
  max_pods_per_node  = 110
  https              = true

  # Add team, cost-center, ... as your org needs.
  tags = {
    env        = "prod"
    platform   = "acme"
    managed-by = "terraform"
  }
}

output "cluster_id" {
  value = module.platform.cluster_id
}

output "nat_ip" {
  value = module.platform.nat_ip
}

output "db_endpoint" {
  value = module.platform.db_endpoint
}

output "gateway_fqdn" {
  value = module.platform.gateway_fqdn
}

output "alb_id" {
  value = module.platform.alb_id
}

output "alb_client_id" {
  value = module.platform.alb_client_id
}
