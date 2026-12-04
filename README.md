# CodePress runner pool modules

Terraform modules that let [CodePress](https://codepress.dev) run your
organization's cloud agent sessions on servers in your own cloud account.

| Path                       | Where            | What it makes                                                                  |
| -------------------------- | ---------------- | ------------------------------------------------------------------------------ |
| `aws-ecs`                  | AWS              | An ECS cluster on Graviton servers that scales to zero when idle               |
| `gcp`                      | Google Cloud     | A group of Intel servers that starts at zero and grows when sessions wait      |
| `cloud-init/generic.yaml`  | Any Linux server | A cloud-init file that joins a dedicated or on-premises server; it stays on    |

The full guide, including what stays in your account and what still goes
through CodePress, is at
[codepress.dev/docs/run-agents-in-your-cloud](https://codepress.dev/docs/run-agents-in-your-cloud).

## Quick start (AWS)

Settings > Computers > Your cloud in CodePress shows this block with your
organization's external ID filled in:

```hcl
module "codepress_agents" {
  source      = "github.com/quantfive/terraform-codepress-runner-pool//aws-ecs?ref=v1.1.0"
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

## Quick start (Google Cloud)

Create a join key for Google Cloud in Settings > Computers > Your cloud, put
it in Secret Manager as `codepress-join-key`, then apply:

```hcl
module "codepress_runners" {
  source          = "github.com/quantfive/terraform-codepress-runner-pool//gcp?ref=v1.1.0"
  join_key_secret = "codepress-join-key"
  machine_type    = "n2-standard-8"
  max_servers     = 10
}
```

The group starts at zero servers; a scaler grows it when sessions wait. See
[gcp/README.md](gcp/README.md).

## Dedicated and on-premises Linux servers

Create a join key for Any Linux server in Settings, then give the server
[cloud-init/generic.yaml](cloud-init/generic.yaml) with your key in place of
the placeholder (Settings also shows the file with the key filled in). The
server needs Linux x64 and KVM (`/dev/kvm`), and stays on.

- **Hetzner dedicated servers** (AX, EX and other root servers) have KVM: use
  this file, or, without cloud-init, write the key file and run
  `host-bootstrap.sh --join-key-file /etc/codepress/join-key` yourself.
- **Hetzner Cloud** VMs do not expose KVM, so they cannot run sessions.
- **On-premises servers**: any Linux x64 server with KVM enabled in its
  firmware, with outbound HTTPS to CodePress.

## Releases

Releases are tagged `v<version>`; [CHANGELOG.md](CHANGELOG.md) says which ones
are required. This repository is a mirror: changes are made in CodePress's own
repository and published here.
