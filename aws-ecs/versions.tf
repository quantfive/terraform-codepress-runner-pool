terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.40.0, < 7.0.0"
    }
  }
}

locals {
  # The release of this module. Published as tag v<module_version> on
  # github.com/quantfive/terraform-codepress-runner-pool, written to the ECS
  # cluster's codepress:module-version tag and to the connection output, and
  # listed in ../CHANGELOG.md. CI fails a release tag that does not match.
  module_version = "1.0.0"
}
