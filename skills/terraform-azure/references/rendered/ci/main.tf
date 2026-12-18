# What lets GitHub Actions push images to acmeimages, with no secrets. Apply once, after the
# bootstrap created the registry. Its own root, so it stays when an env is destroyed.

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
    key                  = "ci.tfstate"
    use_azuread_auth     = true
    use_cli              = true
  }
}

locals {
  subscriptions = jsondecode(file("${path.module}/../subscriptions.json"))
}

provider "azurerm" {
  subscription_id                = local.subscriptions["acme-ops"]
  resource_providers_to_register = ["Microsoft.ManagedIdentity"]
  features {}
}

data "azurerm_client_config" "current" {}

resource "azurerm_user_assigned_identity" "ci" {
  name                = "github-ci"
  location            = "northeurope"
  resource_group_name = "ops"
  tags                = { platform = "acme", managed-by = "terraform" }
}

# Only main of this one repo gets a token; pull requests and forks are rejected here. Azure
# matches the subject only, so unlike GCP and AWS any workflow on main of the repo can push.
resource "azurerm_federated_identity_credential" "github" {
  name                      = "github-main"
  user_assigned_identity_id = azurerm_user_assigned_identity.ci.id
  audience                  = ["api://AzureADTokenExchange"]
  issuer                    = "https://token.actions.githubusercontent.com"
  subject                   = "repo:acme/app:ref:refs/heads/main"
}

# Push to this registry only, nothing else in the subscription
resource "azurerm_role_assignment" "ci_push" {
  scope                = "/subscriptions/${local.subscriptions["acme-ops"]}/resourceGroups/ops/providers/Microsoft.ContainerRegistry/registries/acmeimages"
  role_definition_name = "AcrPush"
  principal_id         = azurerm_user_assigned_identity.ci.principal_id
  principal_type       = "ServicePrincipal"
}

output "client_id" {
  value = azurerm_user_assigned_identity.ci.client_id
}

output "tenant_id" {
  value = data.azurerm_client_config.current.tenant_id
}

output "subscription_id" {
  value = local.subscriptions["acme-ops"]
}
