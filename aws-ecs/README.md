# aws-ecs: CodePress agent servers in your AWS account

One `terraform apply` makes everything CodePress needs to run your
organization's cloud agent sessions in your AWS account. With no session
running there are no servers running.

## Usage

```hcl
module "codepress_agents" {
  source      = "github.com/quantfive/terraform-codepress-runner-pool//aws-ecs?ref=v1.2.0"
  external_id = "cpx_..." # Settings > Computers > Your cloud
  subnet_ids  = ["subnet-aaaa", "subnet-bbbb"]
  max_servers = 4
}

output "codepress_connection" {
  value     = module.codepress_agents.connection
  sensitive = true
}
```

Then `terraform output -raw codepress_connection` prints the JSON to paste.

The subnets need outbound internet access: private subnets behind a NAT
gateway, or public subnets with `assign_public_ip = true`. Nothing connects in
to the servers; their security group allows outbound traffic only.

## What it makes

- An **ECS cluster** tagged `codepress:module-version`, with a capacity provider
  (managed scaling, managed termination protection and managed draining) as its
  default strategy.
- An **Auto Scaling group** of AWS Graviton servers, `min_servers` (default 0)
  to `max_servers`, plus a **warm pool** of `warm_servers` stopped spares.
  When a session starts and no server has room, ECS starts one, a spare first.
  Once a server has run no session for 15 minutes (a fixed ECS window), ECS
  lets the group terminate it, and the group prepares a new stopped spare.
  Lowering `max_servers` below the running count stops nothing at once: a
  running server stays (and can take sessions) until that idle window ends.
- A **launch template**: the current ECS-optimized Amazon Linux 2023 ARM64 image
  read from the public SSM parameter at each launch (`resolve:ssm:`), IMDSv2
  required with a hop limit of 1 (tasks cannot reach the server's own role),
  and a `gp3` data volume of `disk_gb` mounted at `/var/lib/codepress`, which
  holds Docker's data, `workspaces/` and `cache/`.
- An **S3 bucket** for session files (encrypted, public access blocked, HTTPS
  only, objects under `sessions/` expire after `session_files_expiry_days`).
- A **CloudWatch log group** `/codepress/<name>` (`log_retention_days`).
- Four **IAM roles**:
  - `<name>-codepress`, which only CodePress's AWS account can assume, and only
    with your external ID. It can describe this cluster and its capacity
    provider; run, describe, list and stop tasks in this cluster; register
    task definitions in the `codepress-agent` family (never privileged) and
    list, describe and deregister revisions; tag what it creates; and pass the
    two task roles below to ECS tasks.
  - `<name>-task`, what a session's container runs as: read and write objects
    under `sessions/` in the bucket, nothing else.
  - `<name>-execution`, for ECS: pull the runner image from CodePress's
    registry and write to the log group.
  - `<name>-instance`, the servers' own role for the ECS agent.

## Inputs

| Name                        | Default            | Notes                                                                 |
| --------------------------- | ------------------ | --------------------------------------------------------------------- |
| `external_id`               | (required)         | Your organization's `cpx_...` value from Settings                     |
| `subnet_ids`                | (required)         | Subnets with outbound internet access, ideally in several zones       |
| `name`                      | `codepress-agents` | Cluster name and resource prefix                                      |
| `max_servers`               | `4`                | Most servers at once; an `r8g.large` runs two sessions                |
| `min_servers`               | `0`                | Servers kept running when idle                                        |
| `warm_servers`              | `1`                | Stopped spares; `0` turns the warm pool off                           |
| `instance_type`             | `r8g.large`        | Must be Graviton (ARM64); an x86 type fails at plan                   |
| `disk_gb`                   | `200`              | Data volume per server                                                |
| `assign_public_ip`          | `false`            | For public subnets without a NAT gateway                              |
| `enable_ssm`                | `false`            | Session Manager access to the servers, for debugging                  |
| `max_server_lifetime_days`  | `7`                | Replace running servers after this long; `0` is off                   |
| `session_files_expiry_days` | `30`               | Bucket lifecycle                                                      |
| `log_retention_days`        | `30`               | CloudWatch retention                                                  |
| `codepress_account_id`      | CodePress's        | Leave the default                                                     |
| `tags`                      | `{}`               | Added to every resource                                               |

## Outputs

`connection` is the JSON to paste into CodePress: `module_version`,
`aws_account_id`, `region`, `role_arn`, `cluster_name`, `capacity_provider`,
`task_role_arn`, `execution_role_arn`, `session_bucket`, `log_group` and
`external_id`. Every ARN and name is also its own output.

## Server images

New servers read the current ECS-optimized image when they launch, with no
apply. Stopped spares keep the image they were launched with until they are
replaced: a server that went into service and was scaled in is replaced by a
new spare, a change to the launch template replaces spares through an instance
refresh, and you can replace them at any time with
`aws autoscaling start-instance-refresh --auto-scaling-group-name <name>`.

## When a server is not ready

Each launch waits at the lifecycle hook `codepress-server-ready` until the
server's first-boot script has mounted the data volume and started Docker; it
then completes the hook itself, on every boot. A server whose script failed is
let through after 5 minutes. To look inside one, apply with
`enable_ssm = true` and open a Session Manager session to it. The script logs
to `/var/log/codepress-user-data.log` and the ready step to
`/var/log/codepress-ready.log`.

## When the disk fills up

A server's Docker images, Git clones, package caches and chats share its data
disk. Every five minutes `codepress-disk-cleanup.timer` reads how full it is.
From 80 % it removes what can be downloaded again, and it stops once the disk
is under 65 %. This frees space, but the disk can still fill:

| When | What it removes |
| --- | --- |
| A session runs on the server | Docker images that no container uses and that arrived more than 10 minutes ago; package caches that sessions lock while they install |
| No session runs | Those, and Git clones and the other package caches (those of Yarn and Bun only once the organization has no checkout left) |
| Never, until the server is replaced | Chat folders, Git checkouts, clones that may hold unpushed work (this includes a clone that a session pushed its own branch from), and the ECS agent's own images |

Caches and clones go only after six hours without use, least recently used
first. Whatever the job cannot check stays.

The job logs to `/var/log/codepress-disk-cleanup.log` on the server: what it
freed, and, when the disk is still over 65 %, how full it is, what it kept and
why. If the disk still fills:

- raise `disk_gb` (200 by default) for a larger data disk, or
- lower `max_server_lifetime_days` (7 by default, 1 at the least). A new server
  starts with an empty disk, so files that were only on the old one are gone.

## Updating

Change `?ref=` to the new release, then `terraform init -upgrade` and
`terraform apply`. CodePress reads the new version from the cluster's tag at
its next check. See [CHANGELOG.md](../CHANGELOG.md).

## Removing

Disconnect in CodePress Settings first, so no new session is placed here, then
`terraform destroy`. Destroy terminates the servers and spares and deletes the
bucket with its session files.
