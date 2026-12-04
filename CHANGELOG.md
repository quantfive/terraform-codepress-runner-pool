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

## 1.0.0

First release. Required for running CodePress agent sessions in your AWS
account.

- `aws-ecs`: an ECS cluster on AWS Graviton servers that scales to zero, with
  stopped spares in a warm pool, a role CodePress assumes with your external
  ID, an S3 bucket for session files and a CloudWatch log group.
- `external_id` and the `connection` output are sensitive, so plans and logs
  do not show your external ID. A root output of `connection` needs
  `sensitive = true`; `terraform output -raw` still prints it.
