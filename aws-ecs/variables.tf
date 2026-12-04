variable "external_id" {
  description = "Your CodePress organization's external ID (starts with cpx_), from Settings > Computers > Your cloud. CodePress can assume this module's role only with it."
  type        = string
  sensitive   = true

  validation {
    condition     = can(regex("^cpx_[0-9a-f]{32}$", var.external_id))
    error_message = "external_id must be the value Settings shows: cpx_ followed by 32 lowercase hex characters."
  }
}

variable "subnet_ids" {
  description = "Subnets for the servers. They need outbound internet access (a NAT gateway, or public subnets with assign_public_ip = true) to reach CodePress and pull the runner image. Use subnets in more than one Availability Zone so a capacity shortage in one zone does not stop sessions."
  type        = list(string)

  validation {
    condition     = length(var.subnet_ids) > 0
    error_message = "subnet_ids needs at least one subnet."
  }
}

variable "name" {
  description = "Name for the ECS cluster, capacity provider, Auto Scaling group and the prefix of every other resource. Lowercase letters, digits and dashes."
  type        = string
  default     = "codepress-agents"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,23}$", var.name))
    error_message = "name must start with a lowercase letter and use at most 24 lowercase letters, digits and dashes."
  }
}

variable "max_servers" {
  description = "Most servers running at once. Each r8g.large server runs two sessions at CodePress's default task size."
  type        = number
  default     = 4

  validation {
    condition     = var.max_servers >= 0 && var.max_servers <= 1000 && floor(var.max_servers) == var.max_servers
    error_message = "max_servers must be a whole number from 0 to 1000."
  }
}

variable "min_servers" {
  description = "Servers kept running even when no session needs them. 0 (the default) scales to zero when idle."
  type        = number
  default     = 0

  validation {
    condition     = var.min_servers >= 0 && floor(var.min_servers) == var.min_servers
    error_message = "min_servers must be a whole number, 0 or more."
  }
}

variable "warm_servers" {
  description = "Stopped spare servers kept ready to start. A stopped spare starts faster than a new server and bills only for its disks while stopped. 0 turns the warm pool off."
  type        = number
  default     = 1

  validation {
    condition     = var.warm_servers >= 0 && var.warm_servers <= 100 && floor(var.warm_servers) == var.warm_servers
    error_message = "warm_servers must be a whole number from 0 to 100."
  }
}

variable "instance_type" {
  description = "EC2 instance type for the servers. Must be an AWS Graviton (ARM64) type, because the runner image is ARM64."
  type        = string
  default     = "r8g.large"

  validation {
    # Graviton families carry a g right after the generation number (m7g,
    # c7gn, r8gd, t4g, im4gn, is4gen, x2gd, g5g); a1 is the first Graviton.
    condition     = can(regex("^(a1|[a-z]+[0-9]+g[a-z]*(-[a-z]+)?)\\.[a-z0-9-]+$", var.instance_type))
    error_message = "instance_type must be an AWS Graviton (ARM64) type such as r8g.large, m8g.xlarge or c7g.2xlarge. x86 types (for example m7i.large or r6a.large) cannot run the ARM64 runner image."
  }
}

variable "disk_gb" {
  description = "Size in GiB of each server's data volume (gp3), which holds Docker's images and containers, session workspaces and package caches."
  type        = number
  default     = 200

  validation {
    condition     = var.disk_gb >= 50 && var.disk_gb <= 16384
    error_message = "disk_gb must be from 50 to 16384."
  }
}

variable "assign_public_ip" {
  description = "Give each server a public IPv4 address. Use it with public subnets that have no NAT gateway; leave it false for private subnets."
  type        = bool
  default     = false
}

variable "enable_ssm" {
  description = "Let AWS Systems Manager (Session Manager) reach the servers, for debugging a server from your account. Adds AmazonSSMManagedInstanceCore to the servers' own role; a session's task still cannot use that role."
  type        = bool
  default     = false
}

variable "max_server_lifetime_days" {
  description = "Replace a running server after this many days so it picks up the newest ECS-optimized image. 0 turns it off. Stopped spares are not replaced by this; see the README."
  type        = number
  default     = 7

  validation {
    condition     = var.max_server_lifetime_days == 0 || (var.max_server_lifetime_days >= 1 && var.max_server_lifetime_days <= 365)
    error_message = "max_server_lifetime_days must be 0 (off) or from 1 to 365."
  }
}

variable "session_files_expiry_days" {
  description = "Days after which session files in the bucket are deleted."
  type        = number
  default     = 30

  validation {
    condition     = var.session_files_expiry_days >= 1
    error_message = "session_files_expiry_days must be 1 or more."
  }
}

variable "log_retention_days" {
  description = "Days CloudWatch keeps session logs."
  type        = number
  default     = 30

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653], var.log_retention_days)
    error_message = "log_retention_days must be a value CloudWatch Logs accepts, such as 7, 14, 30, 90 or 365."
  }
}

variable "codepress_account_id" {
  description = "The AWS account CodePress runs in; its role is the only principal this module's role trusts. Leave the default."
  type        = string
  default     = "660976280946"

  validation {
    condition     = can(regex("^[0-9]{12}$", var.codepress_account_id))
    error_message = "codepress_account_id must be a 12-digit AWS account ID."
  }
}

variable "tags" {
  description = "Tags added to every resource this module creates."
  type        = map(string)
  default     = {}
}
