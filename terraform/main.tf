locals {
  apis = [
    "run.googleapis.com",
    "sqladmin.googleapis.com",
    "storage.googleapis.com",
    "artifactregistry.googleapis.com",
    "iam.googleapis.com",
  ]
  image = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.repo.repository_id}/social-api:${var.image_tag}"
}

# Suffix so bucket/instance names are unique (Cloud SQL names can't be reused for ~1 week after delete).
resource "random_id" "suffix" {
  byte_length = 3
}

# ---------------------------------------------------------------------------
# 1. APIs
# ---------------------------------------------------------------------------
resource "google_project_service" "apis" {
  for_each           = toset(local.apis)
  service            = each.value
  disable_on_destroy = false
}

# ---------------------------------------------------------------------------
# 2. Artifact Registry (where we push the Docker image)
# ---------------------------------------------------------------------------
resource "google_artifact_registry_repository" "repo" {
  location      = var.region
  repository_id = "social-app"
  format        = "DOCKER"
  depends_on    = [google_project_service.apis]
}

# ---------------------------------------------------------------------------
# 3. GCS bucket for media (private; the app streams images to clients)
# ---------------------------------------------------------------------------
resource "google_storage_bucket" "media" {
  name                        = "${var.project_id}-social-media-${random_id.suffix.hex}"
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = true # lets `terraform destroy` delete a non-empty bucket
  depends_on                  = [google_project_service.apis]
}

# ---------------------------------------------------------------------------
# 4. Cloud SQL for PostgreSQL (smallest/cheapest tier)
# ---------------------------------------------------------------------------
resource "google_sql_database_instance" "db" {
  name                = "social-db-${random_id.suffix.hex}"
  database_version    = "POSTGRES_15"
  region              = var.region
  deletion_protection = false

  settings {
    edition           = "ENTERPRISE" # shared-core tiers aren't available on ENTERPRISE_PLUS
    tier              = "db-f1-micro"
    availability_type = "ZONAL"
    disk_size         = 10

    # Public IP but NO authorized networks: the only way in is the Cloud SQL
    # connector (IAM-authenticated), which Cloud Run uses via the /cloudsql socket.
    ip_configuration {
      ipv4_enabled = true
    }
    backup_configuration {
      enabled = false
    }
  }

  depends_on = [google_project_service.apis]
}

resource "google_sql_database" "social" {
  name     = "social"
  instance = google_sql_database_instance.db.name
}

resource "google_sql_user" "app" {
  name     = "app"
  instance = google_sql_database_instance.db.name
  password = var.db_password
}

# ---------------------------------------------------------------------------
# 5. Service account the Cloud Run service runs as (least privilege)
# ---------------------------------------------------------------------------
resource "google_service_account" "run" {
  account_id   = "social-api-sa"
  display_name = "Cloud Run social API"
  depends_on   = [google_project_service.apis]
}

resource "google_project_iam_member" "run_sql_client" {
  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "serviceAccount:${google_service_account.run.email}"
}

# Scoped to the one bucket, not the whole project.
resource "google_storage_bucket_iam_member" "run_media" {
  bucket = google_storage_bucket.media.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.run.email}"
}

# ---------------------------------------------------------------------------
# 6. Cloud Run service
# ---------------------------------------------------------------------------
resource "google_cloud_run_v2_service" "api" {
  name                = "social-api"
  location            = var.region
  ingress             = "INGRESS_TRAFFIC_ALL"
  deletion_protection = false

  template {
    service_account = google_service_account.run.email

    scaling {
      min_instance_count = 0 # scale to zero when idle
      max_instance_count = 2
    }

    # Mounts a Unix socket for the Cloud SQL instance at /cloudsql/<connection_name>
    volumes {
      name = "cloudsql"
      cloud_sql_instance {
        instances = [google_sql_database_instance.db.connection_name]
      }
    }

    containers {
      image = local.image

      ports {
        container_port = 8080
      }

      resources {
        limits = {
          cpu    = "1"
          memory = "512Mi"
        }
      }

      env {
        name  = "DB_HOST"
        value = "/cloudsql/${google_sql_database_instance.db.connection_name}"
      }
      env {
        name  = "DB_NAME"
        value = google_sql_database.social.name
      }
      env {
        name  = "DB_USER"
        value = google_sql_user.app.name
      }
      env {
        name  = "DB_PASS"
        value = var.db_password
      }
      env {
        name  = "BUCKET_NAME"
        value = google_storage_bucket.media.name
      }
      env {
        name  = "JWT_SECRET"
        value = var.jwt_secret
      }

      volume_mounts {
        name       = "cloudsql"
        mount_path = "/cloudsql"
      }
    }
  }

  depends_on = [
    google_project_iam_member.run_sql_client,
    google_storage_bucket_iam_member.run_media,
  ]
}

# Make the API publicly reachable (our app does its own JWT auth).
resource "google_cloud_run_v2_service_iam_member" "public" {
  name     = google_cloud_run_v2_service.api.name
  location = google_cloud_run_v2_service.api.location
  role     = "roles/run.invoker"
  member   = "allUsers"
}
