# gcp: CodePress agent servers in your Google Cloud project

One `terraform apply` makes a group of servers in your Google Cloud project
that joins your CodePress organization's runner pool. The group starts at zero
servers, grows when sessions are waiting and goes back to zero when none have
run for a while, so you pay for compute only while agents work.

## Usage

1. In CodePress, open **Settings → Computers → Your cloud**, choose **Add
   servers**, pick **Google Cloud** and create a join key. Copy the key; it is
   shown once.
2. Put the key in Secret Manager in your project:

   ```sh
   printf '%s' 'cpj_...' | gcloud secrets create codepress-join-key \
     --replication-policy=automatic --data-file=-
   ```

3. Add the module and apply:

```hcl
provider "google" {
  project = "your-project"
  region  = "us-central1"
}

module "codepress_runners" {
  source          = "github.com/quantfive/terraform-codepress-runner-pool//gcp?ref=v1.1.0"
  join_key_secret = "codepress-join-key"
  machine_type    = "n2-standard-8"
  max_servers     = 10
}
```

The key never enters Terraform's state: the module names the secret, and the
servers and the scaler read it themselves.

## What it makes

- A **regional managed instance group** of servers, size 0 at first. Each
  server is an Intel N2 or C3 machine with nested virtualization (sessions run
  in virtual machines on it), Ubuntu 24.04 LTS, a 30 GB boot disk and a
  `disk_gb` data disk. The group starts servers in any zone of the region with
  capacity and never moves or replaces a running server by itself.
- A **startup script** that, on every boot, starts `codepress-join.service`.
  That unit mounts the data disk at `/var/lib/codepress-host` (formatting it
  the first time), reads the join key from Secret Manager into a root-only
  file in memory, runs
  CodePress's `host-bootstrap.sh` (which installs the signed CodePress CLI and
  joins), removes the file, and retries every 30 seconds until the join
  succeeds. A joined server takes no new sessions when it shuts down, waits up
  to 10 minutes for running ones, and leaves the pool.
- A **scaler**: a Cloud Scheduler job that every minute calls a Cloud Run
  function. The function reads demand from CodePress with the join key and
  sets the group's size, never above `max_servers`. It grows the group at
  once. It never shrinks the group part of the way: the group decides which
  server a smaller size removes, and any of them may be running a session. So
  the group stays at its peak size until demand has been zero for CodePress's
  settle hold (about 10 minutes after the last session ends), and then goes
  to zero. If the function cannot read demand, the size stays as it was.
- A **firewall rule** at priority 900 that refuses all inbound traffic to the
  servers. They only connect out: to CodePress, Google APIs and package
  mirrors.
- **Service accounts**: `<name>-server` (reads the key's secret, writes logs),
  `<name>-scaler` (reads the key's secret; a custom role that can only read and
  resize instance groups; invokes the function) and `<name>-build` (builds the
  function with Cloud Build).
- A **Cloud Storage bucket** for the function's source.
- With `enable_apis` (default on), the APIs above: Compute Engine, Secret
  Manager, Cloud Run functions, Cloud Build, Artifact Registry, Cloud Run,
  Cloud Scheduler, IAM and Cloud Storage. Destroying the module leaves them on.

## Inputs

| Name               | Default                     | What it does                                                                                                                                  |
| ------------------ | --------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------- |
| `join_key_secret`  | (required)                  | The secret with your join key: a name in the project, or `projects/<project>/secrets/<name>`.                                                 |
| `api_base`         | `https://api.codepress.dev` | The CodePress API. Leave it.                                                                                                                  |
| `machine_type`     | `n2-standard-8`             | An Intel N2 or C3 type. AMD (n2d, c3d, t2d) and Arm (t2a, c4a) types fail at `terraform plan`: Google Cloud has nested virtualization on Intel only. |
| `max_servers`      | `10`                        | Most servers at once.                                                                                                                         |
| `network`          | `default`                   | The VPC network.                                                                                                                              |
| `subnetwork`       | `null`                      | The subnetwork in the region; null uses the network's (auto-mode networks).                                                                   |
| `assign_public_ip` | `true`                      | An external address per server. Set false when the subnetwork has Cloud NAT.                                                                  |
| `disk_gb`          | `200`                       | Data disk size per server.                                                                                                                    |
| `name`             | `codepress-runners`         | Group name and prefix of every resource.                                                                                                      |
| `project`, `region`| provider's                  | Where everything goes.                                                                                                                        |
| `zones`            | every zone in the region    | Zones the group may use; set it when your machine type is not offered in all of them.                                                         |
| `scaler_schedule`  | `* * * * *`                 | How often the scaler runs (cron, UTC).                                                                                                        |
| `enable_apis`      | `true`                      | Turn on the APIs the module needs.                                                                                                            |
| `labels`           | `{}`                        | Labels on every resource that takes them.                                                                                                     |

Each server's agent count comes from its size (`--slots auto`): an
`n2-standard-8` runs one agent. Set the join key's **Agents per server** in
Settings to match, so CodePress asks for the right number of servers.

## Outputs

`module_version`, `instance_group`, `instance_group_self_link`,
`instance_template`, `server_service_account`, `scaler_function`,
`scaler_service_account` and `scaler_job`.

## When a server does not join

The server appears under **Settings → Computers** once it joins. If it does
not, connect to it (add a firewall rule at a priority below 900 that allows
SSH from IAP, `35.235.240.0/20`, to the `<name>-server` service account, and
remove it when you are done) and read `/var/log/codepress-startup.log` and
`/var/log/codepress-join.log`. Common causes: the secret does not exist or
holds something other than the key, the key was revoked or is full (its most
servers), or the subnetwork has no route to the internet.

The scaler's runs are in Cloud Logging under the `<name>-scaler` function;
each run logs the demand, the group's size before and the size it set.

## Updating

Change `?ref=` to the new release, then `terraform init -upgrade` and
`terraform apply`. A new instance template reaches new servers; running ones
keep theirs until the group reaches zero. [CHANGELOG.md](../CHANGELOG.md)
says what each release changes.

## Removing

1. Revoke the join key in **Settings → Computers → Your cloud**, so no server
   can join with it again.
2. Run `terraform destroy`. It deletes the servers (each leaves the pool as it
   shuts down), the scaler and everything else above. It does not delete the
   secret, which you made; delete it with
   `gcloud secrets delete codepress-join-key`.
3. A server that could not leave (it was still running a session) is listed
   under **Settings → Computers** as offline; CodePress retires it after about
   15 minutes, or remove it there yourself.
