terraform {
  required_version = ">= 1.5.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 6.0.0, < 8.0.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = ">= 2.4.0, < 3.0.0"
    }
  }
}

locals {
  # The release of this module. Published as tag v<module_version> on
  # github.com/quantfive/terraform-codepress-runner-pool, written to every
  # resource's codepress-module-version label and to the module_version
  # output, and listed in ../CHANGELOG.md. Every module in the repository
  # carries the same version; CI fails a release tag that does not match.
  module_version = "1.1.0"
}
