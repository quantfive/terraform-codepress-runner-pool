output "connection" {
  description = "Paste this into CodePress (Settings > Computers > Your cloud > Connect). Read it with: terraform output -raw connection"
  # It carries the external ID, so plans and logs show it as (sensitive value).
  sensitive = true
  # The fields CodePress's connect API parses
  # (apps/backend/apps/agents/runners/customer_cluster.py, ClusterConnection).
  value = jsonencode({
    module_version     = local.module_version
    aws_account_id     = local.account_id
    region             = local.region
    role_arn           = aws_iam_role.codepress.arn
    cluster_name       = aws_ecs_cluster.this.name
    capacity_provider  = aws_ecs_capacity_provider.this.name
    task_role_arn      = aws_iam_role.task.arn
    execution_role_arn = aws_iam_role.execution.arn
    session_bucket     = aws_s3_bucket.sessions.id
    log_group          = aws_cloudwatch_log_group.this.name
    external_id        = var.external_id
  })

  depends_on = [aws_ecs_cluster_capacity_providers.this, aws_iam_role_policy.codepress]
}

output "module_version" {
  description = "This module's release."
  value       = local.module_version
}

output "role_arn" {
  description = "The role CodePress assumes with your external ID."
  value       = aws_iam_role.codepress.arn
}

output "cluster_arn" {
  description = "The ECS cluster agent sessions run in."
  value       = aws_ecs_cluster.this.arn
}

output "capacity_provider_name" {
  description = "The cluster's capacity provider."
  value       = aws_ecs_capacity_provider.this.name
}

output "autoscaling_group_name" {
  description = "The Auto Scaling group of servers."
  value       = aws_autoscaling_group.this.name
}

output "launch_template_id" {
  description = "The servers' launch template."
  value       = aws_launch_template.servers.id
}

output "task_role_arn" {
  description = "The role each agent session's container runs as."
  value       = aws_iam_role.task.arn
}

output "execution_role_arn" {
  description = "The role ECS uses to pull the runner image and write logs."
  value       = aws_iam_role.execution.arn
}

output "instance_role_arn" {
  description = "The servers' own role (ECS agent only)."
  value       = aws_iam_role.instance.arn
}

output "session_bucket" {
  description = "The S3 bucket for session files."
  value       = aws_s3_bucket.sessions.id
}

output "log_group_name" {
  description = "The CloudWatch log group for agent sessions."
  value       = aws_cloudwatch_log_group.this.name
}

output "security_group_id" {
  description = "The servers' security group (outbound only)."
  value       = aws_security_group.servers.id
}
