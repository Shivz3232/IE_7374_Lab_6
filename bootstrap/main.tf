# Bootstrap: creates the GCS bucket that holds the MAIN stack's Terraform state.
# This tiny stack uses LOCAL state (chicken-and-egg: the bucket can't store the
# state of the thing that creates it). Run it once per project.
terraform {
  required_version = ">= 1.5"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 6.0"
    }
  }
}

variable "project_id" {
  type = string
}

variable "region" {
  type    = string
  default = "us-central1"
}

provider "google" {
  project = var.project_id
  region  = var.region
}

# Brand-new projects need Resource Manager + Service Usage enabled before the
# Terraform provider can manage other APIs. NOTE: on a truly fresh project you may
# have to enable these once by hand first (see README):
#   gcloud services enable cloudresourcemanager.googleapis.com serviceusage.googleapis.com
resource "google_project_service" "base" {
  for_each = toset([
    "cloudresourcemanager.googleapis.com",
    "serviceusage.googleapis.com",
    "storage.googleapis.com",
  ])
  service            = each.value
  disable_on_destroy = false
}

resource "google_storage_bucket" "tfstate" {
  name                        = "${var.project_id}-tfstate"
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false # protect state from accidental deletion

  # Every state write is a new object version, so you can roll back a bad state.
  versioning {
    enabled = true
  }

  # Keep only the 10 most recent non-current versions.
  lifecycle_rule {
    condition {
      num_newer_versions = 10
      with_state         = "ARCHIVED"
    }
    action {
      type = "Delete"
    }
  }

  depends_on = [google_project_service.base]
}

output "state_bucket" {
  value = google_storage_bucket.tfstate.name
}
