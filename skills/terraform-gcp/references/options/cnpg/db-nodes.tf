# Dedicated, tainted nodes so Postgres doesn't fight app pods for CPU, memory and disk I/O.
# node_count is per zone: 3 nodes in a regional cluster (one per replica), 1 in a zonal one.
resource "google_container_node_pool" "postgres" {
  name       = "postgres"
  cluster    = google_container_cluster.gke.id
  location   = google_container_cluster.gke.location
  node_count = 1

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  upgrade_settings {
    strategy        = "SURGE"
    max_surge       = 1
    max_unavailable = 0
  }

  node_config {
    machine_type    = var.db_machine_type
    disk_type       = "pd-balanced"
    disk_size_gb    = 50
    image_type      = "COS_CONTAINERD"
    service_account = google_service_account.gke_nodes.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]
    tags            = [local.node_tag]

    taint {
      key    = "dedicated"
      value  = "postgres"
      effect = "NO_SCHEDULE"
    }

    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }

    labels = {
      workload = "postgres"
    }
  }

  depends_on = [google_project_iam_member.gke_nodes, google_artifact_registry_repository_iam_member.gke_nodes]
}
