output "module_version" {
  description = "This module's release."
  value       = local.module_version
}

output "instance_group" {
  description = "The managed instance group the servers run in. Its size is set by the scaler; it starts at 0."
  value       = google_compute_region_instance_group_manager.servers.name
}

output "instance_group_self_link" {
  description = "The instance group manager's self link."
  value       = google_compute_region_instance_group_manager.servers.self_link
}

output "instance_template" {
  description = "The instance template new servers start from."
  value       = google_compute_instance_template.servers.self_link_unique
}

output "server_service_account" {
  description = "The servers' service account. It can read the join key's secret and write logs."
  value       = google_service_account.server.email
}

output "scaler_function" {
  description = "The Cloud Run function that sets the group's size from CodePress demand."
  value       = google_cloudfunctions2_function.scaler.name
}

output "scaler_service_account" {
  description = "The scaler's service account. It can read the join key's secret and read and resize instance groups."
  value       = google_service_account.scaler.email
}

output "scaler_job" {
  description = "The Cloud Scheduler job that runs the scaler."
  value       = google_cloud_scheduler_job.scaler.name
}
