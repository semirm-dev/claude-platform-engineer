# Base backups + WAL archive, written by the Barman Cloud plugin. Retention is set in the
# ObjectStore (k8s/<env>/postgres.yaml). The backup identity can delete blobs, so a compromised Postgres pod could
# too: deleted and overwritten blobs stay restorable for 30 days.
resource "azurerm_storage_account" "backups" {
  name                            = var.backup_account
  location                        = var.region
  resource_group_name             = azurerm_resource_group.env.name
  account_tier                    = "Standard"
  account_replication_type        = "ZRS"
  allow_nested_items_to_be_public = false
  shared_access_key_enabled       = false # Entra ID only

  blob_properties {
    versioning_enabled = true

    delete_retention_policy {
      days = 30
    }

    container_delete_retention_policy {
      days = 30
    }
  }

  tags = var.tags

  lifecycle {
    prevent_destroy = true
  }
}

resource "azurerm_storage_container" "backups" {
  name               = "pg-backups"
  storage_account_id = azurerm_storage_account.backups.id
}

resource "azurerm_storage_management_policy" "backups" {
  storage_account_id = azurerm_storage_account.backups.id

  rule {
    name    = "expire"
    enabled = true

    filters {
      blob_types = ["blockBlob"]
    }

    actions {
      version {
        delete_after_days_since_creation = 30
      }
    }
  }
}

resource "azurerm_user_assigned_identity" "backup" {
  name                = "${local.cluster}-backup"
  location            = var.region
  resource_group_name = azurerm_resource_group.env.name
  tags                = var.tags
}

# The service account CNPG creates for Cluster "pg".
resource "azurerm_federated_identity_credential" "backup" {
  name                      = "backup"
  user_assigned_identity_id = azurerm_user_assigned_identity.backup.id
  audience                  = ["api://AzureADTokenExchange"]
  issuer                    = azurerm_kubernetes_cluster.aks.oidc_issuer_url
  subject                   = "system:serviceaccount:db:pg"
}

resource "azurerm_role_assignment" "backup" {
  scope                = azurerm_storage_container.backups.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_user_assigned_identity.backup.principal_id
  principal_type       = "ServicePrincipal"
}
