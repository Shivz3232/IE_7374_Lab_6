output "service_url" {
  value = google_cloud_run_v2_service.api.uri
}

output "image" {
  description = "Full image path to docker build/push"
  value       = local.image
}

output "bucket_name" {
  value = google_storage_bucket.media.name
}

output "db_connection_name" {
  value = google_sql_database_instance.db.connection_name
}
