# --- Roles -----------------------------------------------------------------------
#
# Four roles:
# - codepress: the only one CodePress can use, by assuming it from its own AWS
#   account with your organization's external ID. It can start, watch and stop
#   agent tasks in this cluster and manage the codepress-agent task family.
# - task: what an agent session's container runs as; read and write session
#   files under sessions/ in this module's bucket, nothing else.
# - execution: what ECS uses to pull the runner image from CodePress's registry
#   and write the session's logs.
# - instance: the servers' own role, for the ECS agent and for completing the
#   server's own launch lifecycle hook. Tasks cannot reach it (IMDSv2 with one
#   hop, see servers.tf).

data "aws_iam_policy_document" "ecs_tasks_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:${local.partition}:ecs:${local.region}:${local.account_id}:*"]
    }
  }
}

# --- CodePress role ----------------------------------------------------------------

data "aws_iam_policy_document" "codepress_trust" {
  statement {
    sid     = "CodePressWithExternalId"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "AWS"
      identifiers = ["arn:${local.partition}:iam::${var.codepress_account_id}:root"]
    }

    condition {
      test     = "StringEquals"
      variable = "sts:ExternalId"
      values   = [var.external_id]
    }
  }
}

resource "aws_iam_role" "codepress" {
  name                 = "${var.name}-codepress"
  description          = "Assumed by CodePress (account ${var.codepress_account_id}) with your external ID to run agent sessions in ECS cluster ${var.name}."
  assume_role_policy   = data.aws_iam_policy_document.codepress_trust.json
  max_session_duration = 3600
  tags                 = local.tags
}

# Exactly the calls apps/backend/apps/agents/runners/customer_cluster.py and
# customer_ecs.py make.
data "aws_iam_policy_document" "codepress" {
  statement {
    sid       = "CheckCluster"
    actions   = ["ecs:DescribeClusters"]
    resources = [local.cluster_arn]
  }

  statement {
    sid       = "CheckCapacityProvider"
    actions   = ["ecs:DescribeCapacityProviders"]
    resources = [local.capacity_provider_arn]
  }

  statement {
    sid       = "RunAgentTasks"
    actions   = ["ecs:RunTask"]
    resources = ["arn:${local.partition}:ecs:${local.region}:${local.account_id}:task-definition/${local.task_family}:*"]

    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [local.cluster_arn]
    }
  }

  statement {
    sid       = "WatchAndStopAgentTasks"
    actions   = ["ecs:DescribeTasks", "ecs:StopTask"]
    resources = ["arn:${local.partition}:ecs:${local.region}:${local.account_id}:task/${var.name}/*"]

    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [local.cluster_arn]
    }
  }

  statement {
    sid       = "ListAgentTasks"
    actions   = ["ecs:ListTasks"]
    resources = ["*"]

    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [local.cluster_arn]
    }
  }

  statement {
    sid       = "RegisterAgentTaskDefinitions"
    actions   = ["ecs:RegisterTaskDefinition"]
    resources = ["arn:${local.partition}:ecs:${local.region}:${local.account_id}:task-definition/${local.task_family}:*"]
  }

  # ECS has no resource-level permissions for these three; they read or retire
  # task definition revisions and cannot start anything.
  statement {
    sid       = "ManageAgentTaskDefinitionRevisions"
    actions   = ["ecs:ListTaskDefinitions", "ecs:DescribeTaskDefinition", "ecs:DeregisterTaskDefinition"]
    resources = ["*"]
  }

  statement {
    sid     = "TagOnCreate"
    actions = ["ecs:TagResource"]
    resources = [
      "arn:${local.partition}:ecs:${local.region}:${local.account_id}:task/${var.name}/*",
      "arn:${local.partition}:ecs:${local.region}:${local.account_id}:task-definition/${local.task_family}:*",
    ]

    condition {
      test     = "StringEquals"
      variable = "ecs:CreateAction"
      values   = ["RunTask", "RegisterTaskDefinition"]
    }
  }

  statement {
    sid       = "PassTaskRoles"
    actions   = ["iam:PassRole"]
    resources = [aws_iam_role.task.arn, aws_iam_role.execution.arn]

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }

  # A privileged container could reach the server itself.
  statement {
    sid       = "NoPrivilegedTasks"
    effect    = "Deny"
    actions   = ["ecs:RegisterTaskDefinition"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "ecs:privileged"
      values   = ["true"]
    }
  }
}

resource "aws_iam_role_policy" "codepress" {
  name   = "codepress-agent-sessions"
  role   = aws_iam_role.codepress.id
  policy = data.aws_iam_policy_document.codepress.json
}

# --- Task role ---------------------------------------------------------------------

resource "aws_iam_role" "task" {
  name               = "${var.name}-task"
  description        = "CodePress agent session containers in ECS cluster ${var.name}: session files only."
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_trust.json
  tags               = local.tags
}

data "aws_iam_policy_document" "task" {
  statement {
    sid       = "SessionFiles"
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = ["${aws_s3_bucket.sessions.arn}/${local.session_prefix}*"]
  }

  statement {
    sid       = "ListSessionFiles"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.sessions.arn]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${local.session_prefix}*"]
    }
  }
}

resource "aws_iam_role_policy" "task" {
  name   = "session-files"
  role   = aws_iam_role.task.id
  policy = data.aws_iam_policy_document.task.json
}

# --- Execution role ----------------------------------------------------------------

resource "aws_iam_role" "execution" {
  name               = "${var.name}-execution"
  description        = "ECS pulls the CodePress runner image and writes session logs for cluster ${var.name}."
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_trust.json
  tags               = local.tags
}

data "aws_iam_policy_document" "execution" {
  statement {
    sid       = "RegistryLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  # CodePress's repository policy decides which accounts may pull; this only
  # lets the role ask.
  statement {
    sid       = "PullRunnerImage"
    actions   = ["ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer"]
    resources = ["arn:${local.partition}:ecr:*:${var.codepress_account_id}:repository/*"]
  }

  statement {
    sid       = "SessionLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.this.arn}:*"]
  }
}

resource "aws_iam_role_policy" "execution" {
  name   = "pull-and-logs"
  role   = aws_iam_role.execution.id
  policy = data.aws_iam_policy_document.execution.json
}

# --- Instance role -----------------------------------------------------------------

resource "aws_iam_role" "instance" {
  name        = "${var.name}-instance"
  description = "ECS agent on CodePress agent servers in cluster ${var.name}."
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
  tags = local.tags
}

resource "aws_iam_role_policy_attachment" "instance_ecs" {
  role       = aws_iam_role.instance.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonEC2ContainerServiceforEC2Role"
}

resource "aws_iam_role_policy_attachment" "instance_ssm" {
  count      = var.enable_ssm ? 1 : 0
  role       = aws_iam_role.instance.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# A server tells Auto Scaling it is ready (codepress-ready.service in the user
# data); this group only.
resource "aws_iam_role_policy" "instance_ready" {
  name = "complete-launch-hook"
  role = aws_iam_role.instance.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "autoscaling:CompleteLifecycleAction"
      Resource = "arn:${local.partition}:autoscaling:${local.region}:${local.account_id}:autoScalingGroup:*:autoScalingGroupName/${var.name}"
    }]
  })
}

resource "aws_iam_instance_profile" "servers" {
  name = "${var.name}-instance"
  role = aws_iam_role.instance.name
  tags = local.tags
}
