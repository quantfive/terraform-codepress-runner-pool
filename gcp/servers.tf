# --- Servers: instance template and managed instance group -------------------------

locals {
  # Resolved at each instance creation, so a new server gets the current
  # Ubuntu 24.04 LTS image with no apply.
  image = "projects/ubuntu-os-cloud/global/images/family/ubuntu-2404-lts-amd64"

  # The data disk appears as /dev/disk/by-id/google-<device name>.
  data_device_name = "codepress-data"

  startup_script = templatefile("${path.module}/templates/startup.sh.tftpl", {
    api_base         = var.api_base
    bootstrap_url    = "https://codepress.dev/terminal/host-bootstrap.sh"
    data_device_name = local.data_device_name
    secret_name      = local.secret_name
  })

  zones = length(var.zones) > 0 ? var.zones : data.google_compute_zones.region[0].names
}

data "google_compute_zones" "region" {
  count = length(var.zones) > 0 ? 0 : 1

  project = local.project
  region  = local.region
  status  = "UP"

  depends_on = [google_project_service.apis]
}

resource "google_compute_instance_template" "servers" {
  project      = local.project
  region       = local.region
  name_prefix  = "${var.name}-"
  description  = "CodePress runner pool servers (${var.name})"
  machine_type = var.machine_type
  labels       = local.labels
  tags         = [var.name]

  # Sessions run in virtual machines inside each server.
  advanced_machine_features {
    enable_nested_virtualization = true
  }

  metadata = {
    block-project-ssh-keys = "TRUE"
    enable-oslogin         = "TRUE"
  }
  metadata_startup_script = local.startup_script

  disk {
    boot         = true
    source_image = local.image
    disk_type    = "pd-balanced"
    disk_size_gb = 30
    auto_delete  = true
    labels       = local.labels
  }

  # The data disk: the runner's data folder (session workspaces, the runner
  # image, package caches). A server is replaced, never repaired, so the disk
  # goes with it.
  disk {
    boot         = false
    device_name  = local.data_device_name
    disk_type    = "pd-balanced"
    disk_size_gb = var.disk_gb
    auto_delete  = true
    labels       = local.labels
  }

  network_interface {
    network    = var.network
    subnetwork = var.subnetwork

    dynamic "access_config" {
      for_each = var.assign_public_ip ? [1] : []
      content {
        network_tier = "PREMIUM"
      }
    }
  }

  service_account {
    email  = google_service_account.server.email
    scopes = ["cloud-platform"]
  }

  scheduling {
    automatic_restart   = true
    on_host_maintenance = "MIGRATE"
  }

  lifecycle {
    create_before_destroy = true

    precondition {
      condition     = !local.join_key_secret_is_a_key
      error_message = "join_key_secret contains cpj_, so it holds a join key rather than a Secret Manager secret's name. Put the key in a secret and give its name, such as codepress-join-key."
    }
  }
}

resource "google_compute_region_instance_group_manager" "servers" {
  project            = local.project
  region             = local.region
  name               = var.name
  base_instance_name = var.name
  description        = "CodePress runner pool servers. The ${var.name}-scaler function sets the size from CodePress demand."

  # Starts at zero. The scaler owns the size from then on; ignore_changes
  # keeps a later apply from setting it back.
  target_size = 0

  version {
    name              = "codepress"
    instance_template = google_compute_instance_template.servers.self_link_unique
  }

  # Start servers in whichever zones have capacity, and never move one to
  # rebalance zones: a moved server would lose the sessions it runs.
  distribution_policy_zones        = local.zones
  distribution_policy_target_shape = "ANY"

  # A new template (a module update) reaches new servers only; running
  # servers are never replaced under a session.
  update_policy {
    type                         = "OPPORTUNISTIC"
    minimal_action               = "REPLACE"
    instance_redistribution_type = "NONE"
    max_surge_fixed              = 0
    max_unavailable_fixed        = length(local.zones)
  }

  wait_for_instances = false

  lifecycle {
    ignore_changes = [target_size]

    precondition {
      condition     = local.project != "" && local.region != ""
      error_message = "Set a project and region: on the google provider (project = ..., region = ...) or as this module's project and region inputs."
    }
  }

  depends_on = [
    google_secret_manager_secret_iam_member.server,
    google_project_iam_member.server_logs,
  ]
}
