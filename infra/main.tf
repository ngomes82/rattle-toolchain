variable "project_id" {
  type = string
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id))
    error_message = "Supply the Google Cloud project ID explicitly."
  }
}

provider "google" {
  project = var.project_id
  region  = "us-central1"
  zone    = "us-central1-a"
}

locals {
  name = "rattle-builder"
}

resource "google_compute_network" "build" {
  name                    = local.name
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "build" {
  name          = local.name
  network       = google_compute_network.build.id
  ip_cidr_range = "10.77.0.0/24"
}

resource "google_storage_bucket" "results" {
  name                        = "rattle-${substr(sha256(var.project_id), 0, 24)}"
  location                    = "US-CENTRAL1"
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = true

  soft_delete_policy {
    retention_duration_seconds = 0
  }
  lifecycle_rule {
    condition { age = 3 }
    action { type = "Delete" }
  }
}

resource "google_service_account" "writer" {
  account_id   = "rattle-build-writer"
  display_name = "Temporary Rattle build output writer"
}

resource "google_storage_bucket_iam_member" "writer" {
  bucket = google_storage_bucket.results.name
  role   = "roles/storage.objectCreator"
  member = "serviceAccount:${google_service_account.writer.email}"
}

resource "google_compute_instance" "builder" {
  project      = var.project_id
  zone         = "us-central1-a"
  name         = local.name
  machine_type = "t2d-standard-16"
  depends_on   = [google_storage_bucket_iam_member.writer]

  boot_disk {
    auto_delete = true
    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
      size  = 150
      type  = "pd-balanced"
    }
  }

  # Outbound HTTPS only needs a temporary IP. There are no ingress rules.
  network_interface {
    subnetwork = google_compute_subnetwork.build.id
    access_config {}
  }

  service_account {
    email  = google_service_account.writer.email
    scopes = ["https://www.googleapis.com/auth/devstorage.read_write"]
  }

  scheduling {
    provisioning_model          = "STANDARD"
    automatic_restart           = false
    on_host_maintenance         = "TERMINATE"
    instance_termination_action = "DELETE"
    max_run_duration { seconds = 43200 }
  }

  metadata = {
    block-project-ssh-keys = "TRUE"
    rattle-bucket          = google_storage_bucket.results.name
    rattle-source          = filebase64("${path.module}/../artifacts/source.tgz")
  }
  metadata_startup_script = file("${path.module}/startup.sh")
}

output "bucket" {
  value = google_storage_bucket.results.name
}
