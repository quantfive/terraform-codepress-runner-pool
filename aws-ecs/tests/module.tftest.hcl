# Offline checks: a mocked AWS provider, no account needed.
# Run from infra/byoc/aws-ecs: terraform init -backend=false && terraform test

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "111122223333"
    }
  }

  mock_data "aws_partition" {
    defaults = {
      partition = "aws"
    }
  }

  mock_data "aws_region" {
    defaults = {
      name   = "us-east-2"
      region = "us-east-2"
    }
  }

  mock_data "aws_subnet" {
    defaults = {
      vpc_id = "vpc-0123456789abcdef0"
    }
  }

  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }

  mock_resource "aws_iam_role" {
    defaults = {
      arn = "arn:aws:iam::111122223333:role/mock"
    }
  }

  mock_resource "aws_cloudwatch_log_group" {
    defaults = {
      arn = "arn:aws:logs:us-east-2:111122223333:log-group:/codepress/mock"
    }
  }

  mock_resource "aws_s3_bucket" {
    defaults = {
      arn = "arn:aws:s3:::codepress-agents-sessions-mock"
      id  = "codepress-agents-sessions-mock"
    }
  }

  mock_resource "aws_autoscaling_group" {
    defaults = {
      arn = "arn:aws:autoscaling:us-east-2:111122223333:autoScalingGroup:00000000-0000-0000-0000-000000000000:autoScalingGroupName/codepress-agents"
    }
  }

  mock_resource "aws_launch_template" {
    defaults = {
      id             = "lt-0123456789abcdef0"
      latest_version = 1
    }
  }

  mock_resource "aws_security_group" {
    defaults = {
      id = "sg-0123456789abcdef0"
    }
  }

  mock_resource "aws_iam_instance_profile" {
    defaults = {
      arn = "arn:aws:iam::111122223333:instance-profile/codepress-agents-instance"
    }
  }
}

variables {
  external_id = "cpx_0123456789abcdef0123456789abcdef"
  subnet_ids  = ["subnet-0123456789abcdef0"]
}

run "defaults" {
  command = apply

  assert {
    condition     = aws_ecs_cluster.this.tags["codepress:module-version"] == local.module_version
    error_message = "The cluster's codepress:module-version tag must be the module version."
  }

  assert {
    condition     = jsondecode(output.connection).module_version == local.module_version
    error_message = "The connection output must carry the module version."
  }

  assert {
    condition = toset(keys(jsondecode(output.connection))) == toset([
      "module_version", "aws_account_id", "region", "role_arn", "cluster_name",
      "capacity_provider", "task_role_arn", "execution_role_arn", "session_bucket",
      "log_group", "external_id",
    ])
    error_message = "The connection output must have exactly the fields CodePress's connect API reads."
  }

  # The external ID stays out of plan and apply logs; `terraform output -raw
  # connection` still prints the whole JSON for the Connect screen.
  assert {
    condition     = issensitive(output.connection) && issensitive(var.external_id)
    error_message = "The external_id variable and the connection output must be sensitive."
  }

  assert {
    condition     = jsondecode(output.connection).external_id == var.external_id
    error_message = "The connection output must carry the organization's external ID."
  }

  assert {
    condition     = aws_autoscaling_group.this.min_size == 0 && aws_autoscaling_group.this.protect_from_scale_in
    error_message = "The group must scale to zero and protect busy servers from scale-in."
  }

  assert {
    condition     = one(aws_autoscaling_group.this.warm_pool).pool_state == "Stopped"
    error_message = "Spares must wait stopped in the warm pool."
  }

  assert {
    condition = (
      one(aws_autoscaling_group.this.initial_lifecycle_hook).lifecycle_transition == "autoscaling:EC2_INSTANCE_LAUNCHING"
      && strcontains(local.user_data, "--lifecycle-hook-name \"${one(aws_autoscaling_group.this.initial_lifecycle_hook).name}\"")
    )
    error_message = "Every launch must wait at a launch hook that the user data completes, so a spare is never stopped half prepared."
  }

  assert {
    condition     = startswith(aws_launch_template.servers.image_id, "resolve:ssm:/aws/service/ecs/optimized-ami/amazon-linux-2023/arm64/")
    error_message = "The launch template must resolve the ECS-optimized ARM64 AMI at launch."
  }

  assert {
    condition = (
      one(aws_launch_template.servers.metadata_options).http_tokens == "required" &&
      one(aws_launch_template.servers.metadata_options).http_put_response_hop_limit == 1
    )
    error_message = "IMDSv2 must be required with a hop limit of 1."
  }
}

run "no_warm_pool" {
  command = plan

  variables {
    warm_servers = 0
  }

  assert {
    condition     = length(aws_autoscaling_group.this.warm_pool) == 0
    error_message = "warm_servers = 0 must turn the warm pool off."
  }
}

run "x86_instance_type_refused" {
  command = plan

  variables {
    instance_type = "m7i.large"
  }

  expect_failures = [var.instance_type]
}

run "amd_instance_type_refused" {
  command = plan

  variables {
    instance_type = "r6a.large"
  }

  expect_failures = [var.instance_type]
}

run "graviton_families_accepted" {
  command = plan

  variables {
    instance_type = "c7gn.2xlarge"
  }
}

run "external_id_shape" {
  command = plan

  variables {
    external_id = "not-an-external-id"
  }

  expect_failures = [var.external_id]
}

run "min_above_max_refused" {
  command = plan

  variables {
    min_servers = 3
    max_servers = 2
  }

  expect_failures = [aws_autoscaling_group.this]
}
