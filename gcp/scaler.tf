# --- Scaler: Cloud Scheduler calls a Cloud Run function every minute ---------------
#
# The function (scaler/index.js) reads demand from CodePress with the join key
# and resizes the instance group, never above max_servers. A failed read leaves
# the size unchanged.

data "archive_file" "scaler" {
  type        = "zip"
  source_dir  = "${path.module}/scaler"
  output_path = "${path.module}/.build/${var.name}-scaler.zip"
}

resource "google_storage_bucket" "scaler_source" {
  project = local.project
  # Bucket names are global; the project ID's hash keeps this one unique.
  name                        = "${var.name}-src-${substr(sha1(local.project), 0, 12)}"
  location                    = upper(local.region)
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = true
  labels                      = local.labels

  depends_on = [google_project_service.apis]
}

resource "google_storage_bucket_object" "scaler_source" {
  bucket = google_storage_bucket.scaler_source.name
  # A new name for new source makes the function rebuild.
  name   = "scaler-${data.archive_file.scaler.output_md5}.zip"
  source = data.archive_file.scaler.output_path
}

resource "google_cloudfunctions2_function" "scaler" {
  project     = local.project
  location    = local.region
  name        = "${var.name}-scaler"
  description = "Sets the ${var.name} instance group's size from CodePress demand."
  labels      = local.labels

  build_config {
    runtime         = "nodejs22"
    entry_point     = "scale"
    service_account = google_service_account.build.id

    source {
      storage_source {
        bucket = google_storage_bucket.scaler_source.name
        object = google_storage_bucket_object.scaler_source.name
      }
    }
  }

  service_config {
    # One run at a time: two runs never resize the group against each other.
    max_instance_count               = 1
    min_instance_count               = 0
    max_instance_request_concurrency = 1
    available_memory                 = "256M"
    timeout_seconds                  = 60
    # Only Cloud Scheduler (and your VPC) can reach it, and only with an
    # identity that may invoke it.
    ingress_settings               = "ALLOW_INTERNAL_ONLY"
    all_traffic_on_latest_revision = true
    service_account_email          = google_service_account.scaler.email

    environment_variables = {
      CODEPRESS_API_BASE        = var.api_base
      CODEPRESS_JOIN_KEY_SECRET = local.secret_name
      CODEPRESS_PROJECT         = local.project
      CODEPRESS_REGION          = local.region
      CODEPRESS_GROUP           = google_compute_region_instance_group_manager.servers.name
      CODEPRESS_MAX_SERVERS     = tostring(var.max_servers)
    }
  }

  depends_on = [
    google_project_iam_member.build,
    google_project_iam_member.scaler,
    google_secret_manager_secret_iam_member.scaler,
  ]
}

resource "google_cloud_run_v2_service_iam_member" "scaler_invoker" {
  project  = local.project
  location = local.region
  name     = google_cloudfunctions2_function.scaler.name
  role     = "roles/run.invoker"
  member   = google_service_account.scaler.member
}

resource "google_cloud_scheduler_job" "scaler" {
  project          = local.project
  region           = local.region
  name             = "${var.name}-scaler"
  description      = "Runs the ${var.name} scaler, which sets the instance group's size from CodePress demand."
  schedule         = var.scaler_schedule
  time_zone        = "Etc/UTC"
  attempt_deadline = "120s"

  # The next run is a minute away; a retry would only overlap it.
  retry_config {
    retry_count = 0
  }

  http_target {
    http_method = "POST"
    uri         = google_cloudfunctions2_function.scaler.service_config[0].uri

    oidc_token {
      service_account_email = google_service_account.scaler.email
      audience              = google_cloudfunctions2_function.scaler.service_config[0].uri
    }
  }

  depends_on = [google_cloud_run_v2_service_iam_member.scaler_invoker]
}
