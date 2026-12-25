# Changelog

Each release is tagged `v<version>` in
[quantfive/terraform-codepress-runner-pool](https://github.com/quantfive/terraform-codepress-runner-pool).
Every entry says whether the update is **required** (CodePress stops placing
sessions on a cluster made by an older module until you apply it) or
**optional** (Settings says an update is available; sessions keep running).

To update, change `?ref=v<version>` in your module's `source`, then run
`terraform init -upgrade` and `terraform apply`. CodePress reads the new
version from your ECS cluster's `codepress:module-version` tag at its next
check; you do not paste the connection again.

## 1.2.0

Optional. Your sessions keep running without it.

- `aws-ecs`: each server now frees space on its data disk. Every five minutes a
  job reads how full the disk is. From 80 % it removes Docker images that no
  container uses and package caches that sessions lock. While no session runs,
  it also removes Git clones and the other package caches. Sessions download all
  of it again when they need it. Chat folders, Git checkouts and clones that may
  hold unpushed work stay until the server is replaced, so the disk can still
  fill. The job's log, `/var/log/codepress-disk-cleanup.log`, then says what it
  kept and why; raise `disk_gb` or lower `max_server_lifetime_days`. New servers
  get the job. A server that is running sessions when you apply the update does
  not have it until that server is replaced.
- `gcp`: nothing changes except its version number.

## 1.1.0

Optional for `aws-ecs`: nothing in it changes except its version number.

- `gcp`: a new module for Google Cloud. It makes a managed instance group of
  Intel N2 or C3 servers with nested virtualization that starts at zero
  servers, and a scaler (a Cloud Run function that Cloud Scheduler runs every
  minute) that sets the group's size from CodePress demand, never above
  `max_servers`. The servers read your join key from Secret Manager and accept
  no inbound connections. An AMD or Arm `machine_type` fails at `terraform
  plan`.
- `cloud-init/generic.yaml`: a cloud-init file that joins any Linux server
  with KVM (a dedicated or on-premises server) to your runner pool with a join
  key. Such a server stays on.

## 1.0.0

First release. Required for running CodePress agent sessions in your AWS
account.

- `aws-ecs`: an ECS cluster on AWS Graviton servers that scales to zero, with
  stopped spares in a warm pool, a role CodePress assumes with your external
  ID, an S3 bucket for session files and a CloudWatch log group.
- `external_id` and the `connection` output are sensitive, so plans and logs
  do not show your external ID. A root output of `connection` needs
  `sensitive = true`; `terraform output -raw` still prints it.
