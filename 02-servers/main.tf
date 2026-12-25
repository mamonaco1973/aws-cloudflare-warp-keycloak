# ==============================================================================
# 02-servers: KEYCLOAK, THE SITES, THE TUNNEL AND ACCESS
# ==============================================================================
#
# The hook: Cloudflare Access can sign users in through an identity
# provider that the internet cannot reach, but only over SAML.
#
#   aws-saml.<zone>  Access login type "saml"  -> WORKS
#   aws-oidc.<zone>  Access login type "oidc"  -> FAILS at the last step
#
# Same browser, same Keycloak, same AD user. The difference is who talks
# to Keycloak:
#
#   SAML  front channel only. Keycloak hands the signed assertion to the
#         BROWSER, which posts it to <team>.cloudflareaccess.com. Cloudflare
#         checks the signature with the certificate it was given at setup
#         and never calls Keycloak.
#   OIDC  the browser brings back only a code. Cloudflare's own servers
#         must then call Keycloak's token endpoint to swap it for tokens,
#         and Keycloak's name resolves to a 10.x address: unreachable.
#
# What this stage builds:
#
#   keycloak.tf    Keycloak 26 (Docker), LDAPS federation to mini-AD, an
#                  OIDC client and a SAML client for Cloudflare
#   alb.tf         ONE internal ALB: Keycloak and both sites by host name
#   cert.tf        one ACM certificate for all three names, validated at
#                  Cloudflare; Keycloak's DNS-only name in the same zone
#   web.tf         Apache, the page both sites show
#   warp.tf        the tunnel's private route to the VPC, and what a WARP
#                  device needs: a service token to enroll with, the
#                  enrollment rule, and a lab-only device profile
#   connector.tf   cloudflared in Docker, its token in SSM Parameter Store
#   tunnel.tf      ONE tunnel, routes for the two sites and nothing else
#   access.tf      the two Access logins, policies and applications
#   secrets.tf     Keycloak's admin password, OIDC client secret and SAML
#                  signing key
#   roles.tf       instance roles
# ==============================================================================

terraform {
  required_providers {
    aws = {
      source = "hashicorp/aws"
    }
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 5.30"
    }
    random = {
      source = "hashicorp/random"
    }
    tls = {
      source = "hashicorp/tls"
    }
  }
}

provider "aws" {
  region = "us-east-1"

  default_tags {
    tags = {
      lab = local.lab
    }
  }
}

# Reads CLOUDFLARE_API_TOKEN from the environment, so the token is never
# in a .tf file, a tfvars file or the state.
provider "cloudflare" {}

# ==============================================================================
# INPUTS
# ==============================================================================

variable "cf_zone" {
  description = "Cloudflare zone for the sites and Keycloak. Set in lab.env."
  type        = string
}

variable "keycloak_host" {
  description = "Keycloak's host label in cf_zone. Set in lab.env."
  type        = string
}

variable "warp_user_email" {
  description = "Email of a person who may enroll a laptop by one-time PIN. Set in git-ignored warp_user.auto.tfvars; empty = no laptop."
  type        = string
  default     = ""
  sensitive   = true
}

variable "keycloak_version" {
  description = "quay.io/keycloak/keycloak image tag"
  type        = string
  default     = "26.8.2"
}

variable "cloudflared_version" {
  description = "cloudflare/cloudflared image tag the connector runs"
  type        = string
  default     = "2026.12.2"
}

variable "realm_name" {
  description = "Keycloak realm Cloudflare signs users in to"
  type        = string
  default     = "mcloud"
}

variable "gate_group" {
  description = "AD group the Access policies admit"
  type        = string
  default     = "apache-users"
}

variable "dns_zone" {
  description = "AD DNS domain (matches 01-directory)"
  type        = string
  default     = "mcloud.mikecloud.com"
}

variable "user_base_dn" {
  description = "Where the AD users and groups live (matches 01-directory)"
  type        = string
  default     = "CN=Users,DC=mcloud,DC=mikecloud,DC=com"
}

variable "vpc_name" {
  description = "Name tag of the VPC built by 01-directory"
  type        = string
  default     = "cf-wkc-vpc"
}

# ==============================================================================
# LOOKUPS
# ==============================================================================

data "aws_region" "current" {}

data "aws_vpc" "lab" {
  filter {
    name   = "tag:Name"
    values = [var.vpc_name]
  }
}

# Subnet Name tags are not unique in an account, so scope to the VPC.
data "aws_subnet" "private" {
  for_each = toset(["cf-wkc-private-a", "cf-wkc-private-b"])

  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.lab.id]
  }

  filter {
    name   = "tag:Name"
    values = [each.key]
  }
}

data "aws_secretsmanager_secret" "ad" {
  for_each = toset(["svc-keycloak", "jsmith", "rpatel"])

  name = "cf-wkc-${each.key}-ad-credentials"
}

# Looked up, never managed: destroy leaves the zone, its other records and
# the Zero Trust organization alone.
data "cloudflare_zone" "cf" {
  filter = {
    name = var.cf_zone
  }
}

data "cloudflare_zero_trust_organization" "org" {
  account_id = data.cloudflare_zone.cf.account.id
}

data "aws_ssm_parameter" "ubuntu_26_04" {
  name = "/aws/service/canonical/ubuntu/server/26.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
}

# ==============================================================================
# SHARED VALUES
# ==============================================================================

locals {
  lab = "aws-cloudflare-warp-keycloak"

  # Everything instances live in; the ALB spans both.
  subnet_a = data.aws_subnet.private["cf-wkc-private-a"].id
  subnet_b = data.aws_subnet.private["cf-wkc-private-b"].id

  # The two sites. Same backend, same users; only the Access login differs.
  sites = {
    aws-saml = {
      fqdn   = "aws-saml.${var.cf_zone}"
      login  = "SAML"
      accent = "#3fb950"
    }
    aws-oidc = {
      fqdn   = "aws-oidc.${var.cf_zone}"
      login  = "OpenID Connect"
      accent = "#58a6ff"
    }
  }

  # Keycloak: a public DNS name with a private address (cert.tf).
  keycloak_fqdn = "${var.keycloak_host}.${var.cf_zone}"
  keycloak_url  = "https://${local.keycloak_fqdn}"
  issuer        = "${local.keycloak_url}/realms/${var.realm_name}"
  oidc_base     = "${local.issuer}/protocol/openid-connect"
  saml_sso_url  = "${local.issuer}/protocol/saml"
  dc_fqdn       = "ad1.${var.dns_zone}"

  # Cloudflare's side. Both logins send the browser back to the same
  # callback; for SAML it is also Cloudflare's entity ID (the "Issuer" of
  # its AuthnRequest), so it is the SAML client's ID in Keycloak.
  account_id  = data.cloudflare_zone.cf.account.id
  team_domain = data.cloudflare_zero_trust_organization.org.auth_domain
  team_name   = split(".", local.team_domain)[0]
  callback    = "https://${local.team_domain}/cdn-cgi/access/callback"

  oidc_client_id = "cloudflare-oidc"
}
