# Dedicated, tainted nodes so Postgres doesn't fight app pods for CPU, memory and disk I/O.
# One per zone: 3 with HA (one per replica), 1 without.
resource "azurerm_kubernetes_cluster_node_pool" "postgres" {
  count                       = length(local.zones)
  name                        = "pg${count.index + 1}"
  kubernetes_cluster_id       = azurerm_kubernetes_cluster.aks.id
  vm_size                     = var.db_machine_type
  zones                       = [local.zones[count.index]]
  vnet_subnet_id              = azurerm_subnet.nodes.id
  max_pods                    = 110
  orchestrator_version        = var.kubernetes_version
  node_count                  = 1
  node_labels                 = { workload = "postgres" }
  node_taints                 = ["dedicated=postgres:NoSchedule"]
  temporary_name_for_rotation = "pg${count.index + 1}tmp"

  upgrade_settings {
    max_surge = "1"
  }

  tags = var.tags
}
