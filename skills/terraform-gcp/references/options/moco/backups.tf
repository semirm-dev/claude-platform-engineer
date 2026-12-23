# Daily dumps + binlogs, written by MOCO's backup job. MOCO never deletes old backups, so
# the bucket expires them, and the backup identity can't delete anything itself.
resource "google_storage_bucket" "mysql_backups" {
  name                        = "${var.project_id}-mysql-backups"
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"

  lifecycle_rule {
    condition {
      age = var.prod ? 30 : 7
    }
    action {
      type = "Delete"
    }
  }

  depends_on = [google_project_service.apis]
}

resource "google_service_account" "mysql_backup" {
  account_id   = "${var.env}-mysql-backup"
  display_name = "MOCO backups (${var.env})"

  depends_on = [google_project_service.apis]
}

resource "google_storage_bucket_iam_member" "mysql_backup" {
  for_each = toset([
    "roles/storage.objectCreator",
    "roles/storage.objectViewer", # restores read and list the backups
  ])
  bucket = google_storage_bucket.mysql_backups.name
  role   = each.value
  member = "serviceAccount:${google_service_account.mysql_backup.email}"
}

# Lets the Kubernetes service account "mysql-backup" in namespace "db" (k8s/<env>/mysql.yaml)
# act as mysql_backup.
resource "google_service_account_iam_member" "mysql_backup_workload_identity" {
  service_account_id = google_service_account.mysql_backup.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${var.project_id}.svc.id.goog[db/mysql-backup]"

  depends_on = [google_container_cluster.gke] # the identity pool exists once the cluster does
}
