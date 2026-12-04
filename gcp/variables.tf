variable "join_key_secret" {
  description = "The Secret Manager secret that holds your CodePress join key (cpj_...), from Settings > Computers > Your cloud > Google Cloud. Give its name in the module's project (codepress-join-key) or its full name (projects/<project>/secrets/<name>). Create the secret before you apply; this module only reads it."
  type        = string
  # Not a secret itself: sensitive so that a join key pasted here by mistake
  # is not printed in plan output.
  sensitive = true

  # A failing validation prints the value, even with sensitive set, when the
  # caller wrote it literally in the module block, so this rule lets any
  # value holding cpj_ through: the instance template refuses that in a
  # precondition that names only local.join_key_secret_is_a_key.
  validation {
    condition     = can(regex("^(projects/[a-z0-9-]+/secrets/)?[A-Za-z0-9_-]{1,255}$", var.join_key_secret)) || strcontains(var.join_key_secret, "cpj_")
    error_message = "join_key_secret must be a Secret Manager secret name such as codepress-join-key, or projects/<project>/secrets/<name>. It is the secret's name, never the join key itself."
  }
}

variable "api_base" {
  description = "The CodePress API the servers join and the scaler asks for demand. Leave the default."
  type        = string
  default     = "https://api.codepress.dev"

  validation {
    condition     = can(regex("^https://[^/?#\\s]+(/[^?#\\s]*)?$", var.api_base)) && !endswith(var.api_base, "/")
    error_message = "api_base must be an HTTPS URL with no trailing slash, such as https://api.codepress.dev."
  }
}

variable "machine_type" {
  description = "Compute Engine machine type for the servers. Sessions run in virtual machines on each server, which needs nested virtualization, and Google Cloud offers that only on Intel processors: use an N2 or C3 type."
  type        = string
  default     = "n2-standard-8"

  validation {
    # N2 (Intel Ice Lake/Cascade Lake) and C3 (Intel Sapphire Rapids), including
    # N2 custom types. n2d, c3d, t2d (AMD) and t2a, c4a (Arm) do not match.
    condition     = can(regex("^(n2-(standard|highmem|highcpu)-[0-9]+|n2-custom-[0-9]+-[0-9]+(-ext)?|c3-(standard|highmem|highcpu)-[0-9]+(-lssd)?)$", var.machine_type))
    error_message = "machine_type must be an Intel N2 or C3 type, such as n2-standard-8, n2-highmem-8 or c3-standard-8. Sessions need nested virtualization, which Google Cloud offers only on Intel: AMD types (n2d, c3d, t2d, c2d) and Arm types (t2a, c4a) cannot run it."
  }
}

variable "max_servers" {
  description = "Most servers running at once. The scaler never sets the group above this, whatever demand CodePress reports."
  type        = number
  default     = 10

  validation {
    condition     = var.max_servers >= 0 && var.max_servers <= 1000 && floor(var.max_servers) == var.max_servers
    error_message = "max_servers must be a whole number from 0 to 1000."
  }
}

variable "network" {
  description = "VPC network for the servers: a name in the module's project or a self link."
  type        = string
  default     = "default"
}

variable "subnetwork" {
  description = "Subnetwork for the servers, in the module's region: a name or a self link. Leave null to use the network's subnetwork in that region (auto-mode networks such as default)."
  type        = string
  default     = null
}

variable "assign_public_ip" {
  description = "Give each server an external IPv4 address so it can reach CodePress. Set false when the subnetwork has Cloud NAT. The module's firewall rule refuses all inbound traffic either way."
  type        = bool
  default     = true
}

variable "disk_gb" {
  description = "Size in GB of each server's data disk (pd-balanced), which holds session workspaces, the runner image and package caches."
  type        = number
  default     = 200

  validation {
    condition     = var.disk_gb >= 50 && var.disk_gb <= 65536 && floor(var.disk_gb) == var.disk_gb
    error_message = "disk_gb must be a whole number from 50 to 65536."
  }
}

variable "name" {
  description = "Name of the instance group and prefix of every other resource. Lowercase letters, digits and dashes."
  type        = string
  default     = "codepress-runners"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,19}$", var.name)) && !endswith(var.name, "-")
    error_message = "name must start with a lowercase letter, use at most 20 lowercase letters, digits and dashes, and not end with a dash."
  }
}

variable "project" {
  description = "Project for every resource. Leave null to use the google provider's project."
  type        = string
  default     = null
}

variable "region" {
  description = "Region for the servers, the scaler function and its schedule. Leave null to use the google provider's region."
  type        = string
  default     = null
}

variable "zones" {
  description = "Zones in the region the group may start servers in. Leave empty to use every zone in the region; set it when your machine type is not offered in all of them."
  type        = list(string)
  default     = []
}

variable "scaler_schedule" {
  description = "How often the scaler asks CodePress for demand, as a cron schedule. Leave the default (every minute): a session waits for a server only until the next run plus the server's start."
  type        = string
  default     = "* * * * *"
}

variable "enable_apis" {
  description = "Turn on the Google Cloud APIs the module uses (Compute Engine, Secret Manager, Cloud Run functions, Cloud Build, Artifact Registry, Cloud Run, Cloud Scheduler, IAM). Destroying the module leaves them on. Set false when your organization manages APIs elsewhere."
  type        = bool
  default     = true
}

variable "labels" {
  description = "Labels added to every resource this module creates that takes labels."
  type        = map(string)
  default     = {}
}
