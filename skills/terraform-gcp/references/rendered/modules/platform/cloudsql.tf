resource "google_sql_database_instance" "pg" {
  name                = "${var.env}-pg"
  region              = var.region
  database_version    = "POSTGRES_16"
  deletion_protection = true

  settings {
    edition           = "ENTERPRISE" # PG16+ defaults to Enterprise Plus, which rejects db-custom tiers
    tier              = var.ha ? "db-custom-2-7680" : "db-custom-1-3840"
    availability_type = var.ha ? "REGIONAL" : "ZONAL"
    disk_autoresize   = true

    deletion_protection_enabled = true # API-level: also blocks deletes from the console and gcloud

    insights_config {
      query_insights_enabled = true # slow-query and load breakdown, free on Enterprise
    }

    ip_configuration {
      ipv4_enabled    = false
      private_network = local.network
      ssl_mode        = "ENCRYPTED_ONLY"
    }

    backup_configuration {
      enabled                        = true
      point_in_time_recovery_enabled = true
      start_time                     = "02:00"

      backup_retention_settings {
        retained_backups = var.prod ? 30 : 7 # daily, so days
      }
    }

    maintenance_window {
      day  = 7
      hour = 3
    }
  }

  depends_on = [google_service_networking_connection.psa]
}
