data "google_client_config" "current" {}

locals {
  project = try(coalesce(var.project, data.google_client_config.current.project), "")
  region  = try(coalesce(var.region, data.google_client_config.current.region), "")

  # The join key's secret: a bare name lives in the module's project. A join
  # key pasted in its place must never be printed: the names below then use a
  # stand-in, so even a failed plan's partial output cannot show the key, and
  # the instance template refuses the plan in a precondition that names only
  # this boolean.
  join_key_secret_is_a_key = strcontains(nonsensitive(var.join_key_secret), "cpj_")
  secret_parts             = split("/", local.join_key_secret_is_a_key ? "refused-join-key" : nonsensitive(var.join_key_secret))
  secret_project           = length(local.secret_parts) == 4 ? local.secret_parts[1] : local.project
  secret_id                = local.secret_parts[length(local.secret_parts) - 1]
  secret_name              = "projects/${local.secret_project}/secrets/${local.secret_id}"

  # Label values allow no dots, so 1.1.0 is written 1-1-0.
  labels = merge(var.labels, {
    codepress-module         = "runner-pool-gcp"
    codepress-module-version = replace(local.module_version, ".", "-")
  })

  apis = toset([
    "artifactregistry.googleapis.com",
    "cloudbuild.googleapis.com",
    "cloudfunctions.googleapis.com",
    "cloudscheduler.googleapis.com",
    "compute.googleapis.com",
    "iam.googleapis.com",
    "run.googleapis.com",
    "secretmanager.googleapis.com",
    "storage.googleapis.com",
  ])
}

resource "google_project_service" "apis" {
  for_each = var.enable_apis ? local.apis : toset([])

  project            = local.project
  service            = each.key
  disable_on_destroy = false

  lifecycle {
    precondition {
      condition     = local.project != "" && local.region != ""
      error_message = "Set a project and region: on the google provider (project = ..., region = ...) or as this module's project and region inputs."
    }
  }
}

# --- Service accounts -----------------------------------------------------------

# The servers' own identity: reads the join key and writes logs, nothing else.
resource "google_service_account" "server" {
  project      = local.project
  account_id   = "${var.name}-server"
  display_name = "CodePress runner pool servers (${var.name})"
  description  = "Reads the CodePress join key from Secret Manager at boot."

  depends_on = [google_project_service.apis]
}

# The scaler function's identity, also used by Cloud Scheduler to call it.
resource "google_service_account" "scaler" {
  project      = local.project
  account_id   = "${var.name}-scaler"
  display_name = "CodePress runner pool scaler (${var.name})"
  description  = "Reads CodePress demand with the join key and resizes the runner pool's instance group."

  depends_on = [google_project_service.apis]
}

# Builds the scaler function's source with Cloud Build.
resource "google_service_account" "build" {
  project      = local.project
  account_id   = "${var.name}-build"
  display_name = "CodePress runner pool scaler build (${var.name})"
  description  = "Builds the runner pool scaler function."

  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_iam_member" "server" {
  project   = local.secret_project
  secret_id = local.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.server.member
}

resource "google_secret_manager_secret_iam_member" "scaler" {
  project   = local.secret_project
  secret_id = local.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.scaler.member
}

resource "google_project_iam_member" "server_logs" {
  project = local.project
  role    = "roles/logging.logWriter"
  member  = google_service_account.server.member
}

# Reading and resizing instance groups, nothing more (resize needs only
# compute.instanceGroupManagers.update).
resource "google_project_iam_custom_role" "scaler" {
  project     = local.project
  role_id     = "codepressScaler_${replace(var.name, "-", "_")}"
  title       = "CodePress runner pool scaler (${var.name})"
  description = "Read and resize the CodePress runner pool's instance group."
  permissions = [
    "compute.instanceGroupManagers.get",
    "compute.instanceGroupManagers.update",
  ]

  depends_on = [google_project_service.apis]
}

resource "google_project_iam_member" "scaler" {
  project = local.project
  role    = google_project_iam_custom_role.scaler.id
  member  = google_service_account.scaler.member
}

resource "google_project_iam_member" "build" {
  project = local.project
  role    = "roles/cloudbuild.builds.builder"
  member  = google_service_account.build.member
}

# --- Firewall ---------------------------------------------------------------------

# Nothing connects in to a server: it only makes outbound connections (to
# CodePress, the runner registry and package mirrors), which the network's
# implied egress rule allows. Priority 900 wins over rules at the default
# 1000, such as the default network's SSH and internal rules.
resource "google_compute_firewall" "deny_ingress" {
  project     = local.project
  name        = "${var.name}-deny-ingress"
  network     = var.network
  description = "CodePress runner pool servers accept no inbound connections."
  direction   = "INGRESS"
  priority    = 900

  deny {
    protocol = "all"
  }

  source_ranges           = ["0.0.0.0/0"]
  target_service_accounts = [google_service_account.server.email]
}
