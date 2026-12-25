# --- Servers: launch template and Auto Scaling group -----------------------------

locals {
  # Resolved by EC2 at each instance launch, so a new server always gets the
  # current ECS-optimized Amazon Linux 2023 (ARM64) image with no apply.
  ami_parameter = "/aws/service/ecs/optimized-ami/amazon-linux-2023/arm64/recommended/image_id"

  # Every launch waits here until the server reports ready (user data), so a
  # spare is never stopped half prepared.
  launch_hook_name = "codepress-server-ready"

  user_data = templatefile("${path.module}/templates/user-data.sh.tftpl", {
    cluster_name = aws_ecs_cluster.this.name
    data_root    = local.data_root
    asg_name     = var.name
    hook_name    = local.launch_hook_name
    disk_cleanup = file("${path.module}/scripts/disk-cleanup.py")
  })

  # cloud-init unpacks gzip itself. AWS counts the bytes before base64.
  user_data_base64    = base64gzip(local.user_data)
  user_data_bytes     = floor(length(trim(local.user_data_base64, "=")) * 6 / 8)
  user_data_max_bytes = 16384
}

resource "aws_launch_template" "servers" {
  name_prefix            = "${var.name}-"
  description            = "CodePress agent servers for ECS cluster ${var.name}"
  image_id               = "resolve:ssm:${local.ami_parameter}"
  instance_type          = var.instance_type
  update_default_version = true
  user_data              = local.user_data_base64

  iam_instance_profile {
    arn = aws_iam_instance_profile.servers.arn
  }

  # IMDSv2 only, one hop: the ECS agent (host network) can read instance
  # metadata, a task's container (one bridge hop further) cannot, so no task
  # can read the instance role's credentials.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    instance_metadata_tags      = "disabled"
  }

  network_interfaces {
    associate_public_ip_address = var.assign_public_ip
    security_groups             = [aws_security_group.servers.id]
    delete_on_termination       = true
  }

  block_device_mappings {
    device_name = "/dev/xvda"

    ebs {
      volume_size           = 30
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  # The data volume: Docker's data root, workspaces/ and cache/ under
  # /var/lib/codepress (templates/user-data.sh.tftpl mounts it).
  block_device_mappings {
    device_name = "/dev/xvdb"

    ebs {
      volume_size           = var.disk_gb
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  monitoring {
    enabled = false
  }

  dynamic "tag_specifications" {
    for_each = ["instance", "volume", "network-interface"]
    content {
      resource_type = tag_specifications.value
      tags          = merge(local.tags, { Name = "${var.name}-server" })
    }
  }

  tags = local.tags

  lifecycle {
    precondition {
      condition     = local.user_data_bytes <= local.user_data_max_bytes
      error_message = "The servers' start script is ${local.user_data_bytes} bytes after compression. AWS allows ${local.user_data_max_bytes}."
    }
  }
}

resource "aws_autoscaling_group" "this" {
  name                      = var.name
  min_size                  = var.min_servers
  max_size                  = var.max_servers
  vpc_zone_identifier       = var.subnet_ids
  health_check_type         = "EC2"
  health_check_grace_period = 120
  # ECS removes this protection from a server only when no session runs on it.
  protect_from_scale_in     = true
  max_instance_lifetime     = var.max_server_lifetime_days == 0 ? null : var.max_server_lifetime_days * 86400
  wait_for_capacity_timeout = "0"
  # Destroy terminates servers still running and stopped spares.
  force_delete           = true
  force_delete_warm_pool = true

  # On the group itself, not a separate resource, so it holds the very first
  # spare too. A server that never reports ready continues after 5 minutes.
  # The provider sets this block only when it creates the group: a later
  # release that changes the hook needs an aws_autoscaling_lifecycle_hook.
  initial_lifecycle_hook {
    name                 = local.launch_hook_name
    lifecycle_transition = "autoscaling:EC2_INSTANCE_LAUNCHING"
    heartbeat_timeout    = 300
    default_result       = "CONTINUE"
  }

  # A server must be able to report ready (and the ECS agent to register) from
  # its first boot.
  depends_on = [
    aws_iam_role_policy.instance_ready,
    aws_iam_role_policy_attachment.instance_ecs,
  ]

  launch_template {
    id      = aws_launch_template.servers.id
    version = aws_launch_template.servers.latest_version
  }

  dynamic "warm_pool" {
    for_each = var.warm_servers > 0 ? [1] : []
    content {
      pool_state                  = "Stopped"
      min_size                    = var.warm_servers
      max_group_prepared_capacity = var.warm_servers
    }
  }

  # A changed launch template (a module update that changes the server) replaces
  # stopped spares and idle servers; servers running sessions keep running and
  # are replaced when they go idle.
  instance_refresh {
    strategy = "Rolling"

    preferences {
      min_healthy_percentage = 0
      # AWS refuses skip_matching for a launch template whose image is an SSM
      # parameter (resolve:ssm:), so a refresh replaces every server it covers.
      skip_matching                = false
      scale_in_protected_instances = "Ignore"
      standby_instances            = "Ignore"
    }
  }

  tag {
    key                 = "AmazonECSManaged"
    value               = "true"
    propagate_at_launch = true
  }

  dynamic "tag" {
    for_each = local.tags
    content {
      key                 = tag.key
      value               = tag.value
      propagate_at_launch = true
    }
  }

  lifecycle {
    # ECS managed scaling owns the desired count.
    ignore_changes = [desired_capacity]

    precondition {
      condition     = var.min_servers <= var.max_servers
      error_message = "min_servers must not be more than max_servers."
    }
  }
}
