variable "project_id" {
  description = "Your GCP project ID"
  type        = string
}

variable "region" {
  type    = string
  default = "us-central1"
}

variable "image_tag" {
  description = "Tag of the app image in Artifact Registry. Bump it (v2, v3, ...) to roll out a new build."
  type        = string
  default     = "v1"
}

# --- Hardcoded lab secrets. Fine for a lab, NEVER do this for real (use Secret Manager). ---
variable "db_password" {
  type    = string
  default = "app-password-123"
}

variable "jwt_secret" {
  type    = string
  default = "lab-jwt-secret-hardcoded-for-class-only"
}
