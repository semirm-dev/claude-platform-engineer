# The key that encrypts dev's Kubernetes Secrets. Apply once, before envs/dev, and never destroy:
# GCP never deletes a key ring and its name stays taken, so keeping it here lets envs/dev be destroyed and rebuilt.

terraform {
  required_version = ">= 1.6"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 7.0"
    }
  }

  backend "gcs" {
    bucket = "acme-tfstate"
    prefix = "kms/dev"
  }
}

provider "google" {
  project = "acme-dev"
  region  = "europe-west1"

  default_labels = {
    env        = "dev"
    platform   = "acme"
    managed-by = "terraform"
  }
}

resource "google_project_service" "cloudkms" {
  service            = "cloudkms.googleapis.com"
  disable_on_destroy = false
}

resource "google_kms_key_ring" "gke" {
  name     = "dev-gke"
  location = "europe-west1"

  depends_on = [google_project_service.cloudkms]
}

resource "google_kms_crypto_key" "gke_secrets" {
  name            = "gke-secrets"
  key_ring        = google_kms_key_ring.gke.id
  rotation_period = "7776000s" # 90 days

  lifecycle {
    prevent_destroy = true # without this key every Secret in the cluster is unreadable
  }
}

output "gke_secrets_key" {
  value = google_kms_crypto_key.gke_secrets.id
}
