data "aws_caller_identity" "current" {}
data "aws_region" "current" {}
data "aws_partition" "current" {}

data "aws_subnet" "first" {
  id = var.subnet_ids[0]
}

locals {
  account_id = data.aws_caller_identity.current.account_id
  # `region` on provider 6, `name` before it.
  region    = try(data.aws_region.current.region, data.aws_region.current.name)
  partition = data.aws_partition.current.partition

  # CodePress registers its task definitions in this family
  # (apps/backend/apps/agents/runners/customer_ecs.py).
  task_family = "codepress-agent"
  # Host paths the runner's task definition binds; the data volume holds them.
  data_root = "/var/lib/codepress"

  cluster_arn           = "arn:${local.partition}:ecs:${local.region}:${local.account_id}:cluster/${var.name}"
  capacity_provider_arn = "arn:${local.partition}:ecs:${local.region}:${local.account_id}:capacity-provider/${var.name}"
  log_group_name        = "/codepress/${var.name}"
  session_prefix        = "sessions/"

  tags = merge(var.tags, {
    "codepress:module" = "terraform-codepress-runner-pool/aws-ecs"
    "codepress:pool"   = var.name
  })
}

# --- ECS cluster -----------------------------------------------------------------

resource "aws_ecs_cluster" "this" {
  name = var.name

  setting {
    name  = "containerInsights"
    value = "disabled"
  }

  # CodePress reads this tag on every check, so a re-applied module is seen
  # without pasting the connection again.
  tags = merge(local.tags, {
    "codepress:module-version" = local.module_version
  })
}

resource "aws_ecs_capacity_provider" "this" {
  name = var.name

  auto_scaling_group_provider {
    auto_scaling_group_arn         = aws_autoscaling_group.this.arn
    managed_termination_protection = "ENABLED"
    managed_draining               = "ENABLED"

    # ECS starts a server when a session's task cannot be placed and, once a
    # server has run no task for 15 minutes (fixed by ECS), lets the group
    # terminate it. From zero servers ECS reports a fixed 200% for any number
    # of waiting tasks, and the group's target tracking then asks for two
    # servers even with a step of 1 (measured), so the step stays at 10 for
    # bursts. The warmup matches the measured launch-to-in-service time of an
    # r8g.large (about 100 seconds including the ready hook).
    managed_scaling {
      status                    = "ENABLED"
      target_capacity           = 100
      minimum_scaling_step_size = 1
      maximum_scaling_step_size = 10
      instance_warmup_period    = 90
    }
  }

  tags = local.tags
}

resource "aws_ecs_cluster_capacity_providers" "this" {
  cluster_name       = aws_ecs_cluster.this.name
  capacity_providers = [aws_ecs_capacity_provider.this.name]

  default_capacity_provider_strategy {
    capacity_provider = aws_ecs_capacity_provider.this.name
    weight            = 1
    base              = 0
  }
}

# --- Logs and session files ------------------------------------------------------

resource "aws_cloudwatch_log_group" "this" {
  name              = local.log_group_name
  retention_in_days = var.log_retention_days
  tags              = local.tags
}

resource "aws_s3_bucket" "sessions" {
  bucket_prefix = "${var.name}-sessions-"
  # Session files are disposable copies; destroy removes them with the bucket.
  force_destroy = true
  tags          = local.tags
}

resource "aws_s3_bucket_public_access_block" "sessions" {
  bucket                  = aws_s3_bucket.sessions.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "sessions" {
  bucket = aws_s3_bucket.sessions.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "sessions" {
  bucket = aws_s3_bucket.sessions.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "sessions" {
  bucket = aws_s3_bucket.sessions.id

  rule {
    id     = "expire-session-files"
    status = "Enabled"

    filter {
      prefix = local.session_prefix
    }

    expiration {
      days = var.session_files_expiry_days
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

resource "aws_s3_bucket_policy" "sessions" {
  bucket = aws_s3_bucket.sessions.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.sessions.arn, "${aws_s3_bucket.sessions.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })

  depends_on = [aws_s3_bucket_public_access_block.sessions]
}

# --- Network ---------------------------------------------------------------------

resource "aws_security_group" "servers" {
  name_prefix = "${var.name}-servers-"
  description = "CodePress agent servers: outbound only"
  vpc_id      = data.aws_subnet.first.vpc_id

  egress {
    description      = "All outbound (CodePress, model providers, package registries, git hosts)"
    from_port        = 0
    to_port          = 0
    protocol         = "-1"
    cidr_blocks      = ["0.0.0.0/0"]
    ipv6_cidr_blocks = ["::/0"]
  }

  tags = merge(local.tags, { Name = "${var.name}-servers" })

  lifecycle {
    create_before_destroy = true
  }
}
