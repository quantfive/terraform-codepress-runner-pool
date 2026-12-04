# Offline checks: a mocked google provider, no Google Cloud project needed.
# Run from infra/byoc/gcp: terraform init -backend=false && terraform test

mock_provider "google" {
  mock_data "google_client_config" {
    defaults = {
      project = "acme-agents"
      region  = "us-central1"
    }
  }

  mock_data "google_compute_zones" {
    defaults = {
      names = ["us-central1-a", "us-central1-b", "us-central1-c", "us-central1-f"]
    }
  }

  mock_resource "google_service_account" {
    defaults = {
      email  = "codepress-runners@acme-agents.iam.gserviceaccount.com"
      member = "serviceAccount:codepress-runners@acme-agents.iam.gserviceaccount.com"
      id     = "projects/acme-agents/serviceAccounts/codepress-runners@acme-agents.iam.gserviceaccount.com"
    }
  }

  mock_resource "google_compute_instance_template" {
    defaults = {
      self_link_unique = "https://www.googleapis.com/compute/v1/projects/acme-agents/regions/us-central1/instanceTemplates/codepress-runners-1?uniqueId=1"
    }
  }

  mock_resource "google_project_iam_custom_role" {
    defaults = {
      id = "projects/acme-agents/roles/codepressScaler_codepress_runners"
    }
  }
}

variables {
  join_key_secret = "codepress-join-key"
}

run "defaults" {
  command = plan

  assert {
    condition     = google_compute_instance_template.servers.advanced_machine_features[0].enable_nested_virtualization == true
    error_message = "Servers must have nested virtualization."
  }

  assert {
    condition     = google_compute_instance_template.servers.machine_type == "n2-standard-8"
    error_message = "The default machine type must be n2-standard-8, as Settings offers."
  }

  assert {
    condition     = google_compute_region_instance_group_manager.servers.target_size == 0
    error_message = "The group must start at zero servers."
  }

  assert {
    condition     = google_compute_region_instance_group_manager.servers.update_policy[0].instance_redistribution_type == "NONE" && google_compute_region_instance_group_manager.servers.update_policy[0].type == "OPPORTUNISTIC"
    error_message = "The group must never move or replace a running server on its own."
  }

  assert {
    condition     = length([for d in google_compute_instance_template.servers.disk : d if !d.boot && d.device_name == "codepress-data" && d.disk_size_gb == 200]) == 1
    error_message = "Each server needs one 200 GB data disk named codepress-data."
  }

  assert {
    condition     = strcontains(google_compute_instance_template.servers.metadata_startup_script, "https://secretmanager.googleapis.com/v1/projects/acme-agents/secrets/codepress-join-key/versions/latest:access")
    error_message = "The startup script must read the join key from the module's secret."
  }

  assert {
    condition     = strcontains(google_compute_instance_template.servers.metadata_startup_script, "--api-base \"https://api.codepress.dev\"")
    error_message = "The startup script must join with the module's api_base."
  }

  assert {
    condition     = length(google_compute_instance_template.servers.network_interface[0].access_config) == 1
    error_message = "By default a server gets an external address to reach CodePress."
  }

  assert {
    condition     = google_compute_firewall.deny_ingress.direction == "INGRESS" && length(google_compute_firewall.deny_ingress.deny) == 1 && google_compute_firewall.deny_ingress.priority < 1000
    error_message = "Servers must refuse all inbound traffic, ahead of default-priority rules."
  }

  assert {
    condition     = google_cloudfunctions2_function.scaler.service_config[0].environment_variables["CODEPRESS_MAX_SERVERS"] == "10"
    error_message = "The scaler must be capped at max_servers."
  }

  assert {
    condition     = google_cloudfunctions2_function.scaler.service_config[0].environment_variables["CODEPRESS_JOIN_KEY_SECRET"] == "projects/acme-agents/secrets/codepress-join-key"
    error_message = "The scaler must read the join key from the module's secret."
  }

  assert {
    condition     = google_cloudfunctions2_function.scaler.service_config[0].ingress_settings == "ALLOW_INTERNAL_ONLY" && google_cloudfunctions2_function.scaler.service_config[0].max_instance_count == 1
    error_message = "The scaler must be internal-only and run one at a time."
  }

  assert {
    condition     = google_cloud_scheduler_job.scaler.schedule == "* * * * *"
    error_message = "The scaler must run every minute by default."
  }

  assert {
    condition     = toset(google_project_iam_custom_role.scaler.permissions) == toset(["compute.instanceGroupManagers.get", "compute.instanceGroupManagers.update"])
    error_message = "The scaler's role must only read and resize instance groups."
  }

  assert {
    condition     = output.module_version == "1.1.0" && google_compute_region_instance_group_manager.servers.name == "codepress-runners"
    error_message = "Module version or group name changed unexpectedly."
  }
}

run "secret_in_another_project_and_private_subnet" {
  command = plan

  variables {
    join_key_secret  = "projects/acme-secrets/secrets/runner-key"
    assign_public_ip = false
    subnetwork       = "agents-us-central1"
    zones            = ["us-central1-a", "us-central1-b"]
    max_servers      = 4
  }

  assert {
    condition     = google_secret_manager_secret_iam_member.server.project == "acme-secrets" && google_secret_manager_secret_iam_member.server.secret_id == "runner-key"
    error_message = "A full secret name must be granted in its own project."
  }

  assert {
    condition     = length(google_compute_instance_template.servers.network_interface[0].access_config) == 0
    error_message = "assign_public_ip = false must leave servers without an external address."
  }

  assert {
    condition     = google_compute_region_instance_group_manager.servers.update_policy[0].max_unavailable_fixed == 2
    error_message = "Chosen zones must set the group's zones."
  }

  assert {
    condition     = google_cloudfunctions2_function.scaler.service_config[0].environment_variables["CODEPRESS_MAX_SERVERS"] == "4"
    error_message = "The scaler must be capped at max_servers."
  }
}

run "c3_accepted" {
  command = plan

  variables {
    machine_type = "c3-standard-8"
  }

  assert {
    condition     = google_compute_instance_template.servers.machine_type == "c3-standard-8"
    error_message = "C3 (Intel) must be accepted."
  }
}

run "amd_machine_type_refused" {
  command = plan

  variables {
    machine_type = "n2d-standard-8"
  }

  expect_failures = [var.machine_type]
}

run "amd_c3d_refused" {
  command = plan

  variables {
    machine_type = "c3d-standard-8"
  }

  expect_failures = [var.machine_type]
}

run "arm_machine_type_refused" {
  command = plan

  variables {
    machine_type = "t2a-standard-8"
  }

  expect_failures = [var.machine_type]
}

run "join_key_instead_of_secret_name_refused" {
  command = plan

  variables {
    # Shaped like a real key (cpj_ and 43 base64url characters), which also
    # fits a secret name's characters; not a real key.
    join_key_secret = "cpj_0123456789abcdefghijABCDEFGHIJ-_klmnopqrstu"
  }

  expect_failures = [
    google_compute_instance_template.servers,
  ]
}

run "join_key_as_full_secret_name_refused" {
  command = plan

  variables {
    join_key_secret = "projects/acme/secrets/cpj_0123456789abcdefghijABCDEFGHIJ-_klmnopqrstu"
  }

  expect_failures = [
    google_compute_instance_template.servers,
  ]
}
