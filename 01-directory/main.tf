# ==============================================================================
# 01-directory: THE NETWORK AND THE DIRECTORY
# ==============================================================================
#
# The part of the lab that 02-servers builds on:
#
#   networking.tf  VPC, one public subnet (the NAT gateway only), two
#                  private subnets, nothing reachable from the internet
#   ad.tf          mini-AD: a Samba 4 domain controller with demo users,
#                  the group "apache-users" and the svc-keycloak bind user
#   accounts.tf    the AD passwords, in Secrets Manager
#
# A separate stage because the domain controller takes several minutes to
# provision, and 02-servers looks its VPC, subnets and secrets up by name.
# ==============================================================================

terraform {
  required_providers {
    aws = {
      source = "hashicorp/aws"
    }
    random = {
      source = "hashicorp/random"
    }
  }
}

# default_tags puts the lab's name on everything AWS makes, the mini-AD
# module's resources included, so destroy.sh's leftover check finds it.
provider "aws" {
  region = "us-east-1"

  default_tags {
    tags = {
      lab = "aws-cloudflare-warp-keycloak"
    }
  }
}
