# CodePress runner pool modules

Terraform modules that let [CodePress](https://codepress.dev) run your
organization's cloud agent sessions on servers in your own cloud account.

| Module    | Cloud | What it makes                                                         |
| --------- | ----- | --------------------------------------------------------------------- |
| `aws-ecs` | AWS   | An ECS cluster on Graviton servers that scales to zero when idle      |

The full guide, including what stays in your account and what still goes
through CodePress, is at
[codepress.dev/docs/run-agents-in-your-cloud](https://codepress.dev/docs/run-agents-in-your-cloud).

## Quick start (AWS)

Settings > Computers > Your cloud in CodePress shows this block with your
organization's external ID filled in:

```hcl
module "codepress_agents" {
  source      = "github.com/quantfive/terraform-codepress-runner-pool//aws-ecs?ref=v1.0.0"
  external_id = "cpx_..."
  subnet_ids  = var.private_subnet_ids
  max_servers = 4
}

output "codepress_connection" {
  value     = module.codepress_agents.connection
  sensitive = true
}
```

Run `terraform apply`, then paste `terraform output -raw codepress_connection`
into Settings.

## Releases

Releases are tagged `v<version>`; [CHANGELOG.md](CHANGELOG.md) says which ones
are required. This repository is a mirror: changes are made in CodePress's own
repository and published here.
