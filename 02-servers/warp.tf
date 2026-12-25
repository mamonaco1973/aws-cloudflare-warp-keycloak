# ==============================================================================
# WARP: A PRIVATE ROUTE INTO THE VPC, FOR ENROLLED DEVICES ONLY
# ==============================================================================
#
# The SAML lab's Keycloak only worked for browsers inside the VPC. This file
# lets a device anywhere reach it, without opening anything to the internet:
#
#   device (WARP client) -> Cloudflare -> tunnel -> cloudflared -> 10.0.0.x
#
#   route          the tunnel announces the VPC's CIDR to Cloudflare, so
#                  WARP traffic for 10.0.0.0/24 is sent down this tunnel
#   enrollment     the account's "who may enroll a device" rule. Two ways
#                  in, neither through Keycloak (a device cannot reach the
#                  private Keycloak until it is enrolled):
#                    service token  the scripted client (warp_client.sh)
#                    one-time PIN   a person's laptop: Cloudflare emails a
#                                   code to warp_user_email (optional)
#   device profile matches only those two; split tunnel INCLUDE mode with
#                  just the lab CIDR and "Traffic only" mode, so the device
#                  sends nothing else through WARP and keeps its own DNS
#
# The route only reaches the device. Cloudflare's own servers, which make
# the OIDC token call, are not WARP devices and still have no way in.
#
# Account-wide: the enrollment app and the one-time PIN login (an account
# has at most one of each; check_env.sh refuses to build over existing
# ones, so destroy deleting them restores the account) and the Gateway
# proxy for TCP (warp_settings.sh turns it on only if it is off, and
# restores it).
# ==============================================================================

# ------------------------------------------------------------------------------
# The private route
# ------------------------------------------------------------------------------
# In the account's default virtual network, where WARP devices look by
# default. Tunnels route private traffic from WARP without any switch of
# their own; the route is what turns it on for this CIDR.
# ------------------------------------------------------------------------------

resource "cloudflare_zero_trust_tunnel_cloudflared_route" "vpc" {
  account_id = local.account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.lab.id
  network    = data.aws_vpc.lab.cidr_block
  comment    = "VPC of the ${local.lab} lab"
}

# ------------------------------------------------------------------------------
# The device's identity
# ------------------------------------------------------------------------------
# One year; the client ID and secret go into the client's MDM file
# (warp_client.sh), never into the repository.
# ------------------------------------------------------------------------------

resource "cloudflare_zero_trust_access_service_token" "device" {
  account_id = local.account_id
  name       = "cf-wkc warp device"
  duration   = "8760h"
}

# ------------------------------------------------------------------------------
# The laptop's way in: a one-time PIN to one email address
# ------------------------------------------------------------------------------
# Only when warp_user_email is set (git-ignored warp_user.auto.tfvars).
# ------------------------------------------------------------------------------

locals {
  laptop = var.warp_user_email != "" ? 1 : 0
}

resource "cloudflare_zero_trust_access_identity_provider" "otp" {
  count = local.laptop

  account_id = local.account_id
  name       = "One-time PIN (cf-wkc lab)"
  type       = "onetimepin"
  config     = {}
}

# ------------------------------------------------------------------------------
# Who may enroll: the token, and that one email
# ------------------------------------------------------------------------------
# "Device enrollment permissions" in the dashboard is an Access application
# of type warp. A service token needs a non_identity rule, a person an
# allow rule, so there are two policies.
# ------------------------------------------------------------------------------

resource "cloudflare_zero_trust_access_policy" "enroll" {
  account_id = local.account_id
  name       = "cf-wkc: enroll with the lab's service token"
  decision   = "non_identity"

  include = [
    {
      service_token = {
        token_id = cloudflare_zero_trust_access_service_token.device.id
      }
    },
  ]
}

resource "cloudflare_zero_trust_access_policy" "enroll_user" {
  count = local.laptop

  account_id = local.account_id
  name       = "cf-wkc: enroll the lab user's laptop"
  decision   = "allow"

  include = [
    {
      email = {
        email = var.warp_user_email
      }
    },
  ]
}

resource "cloudflare_zero_trust_access_application" "enroll" {
  account_id = local.account_id
  # Cloudflare names this app itself; any other name shows as a change on
  # every plan.
  name   = "Warp Login App"
  type   = "warp"
  domain = "${local.team_domain}/warp"

  # A person enrolling sees only the one-time PIN: the Keycloak logins
  # would point the laptop at a Keycloak it cannot reach yet.
  allowed_idps              = [for i in cloudflare_zero_trust_access_identity_provider.otp : i.id]
  auto_redirect_to_identity = local.laptop == 1

  policies = concat(
    [
      {
        id         = cloudflare_zero_trust_access_policy.enroll.id
        precedence = 1
      },
    ],
    [
      for p in cloudflare_zero_trust_access_policy.enroll_user : {
        id         = p.id
        precedence = 2
      }
    ],
  )
}

# ------------------------------------------------------------------------------
# The lab's device profile
# ------------------------------------------------------------------------------
# Matches only the lab's token and the lab user's email, so the account's
# default profile (and any other device) is untouched. Include mode with
# one entry: the VPC CIDR goes through WARP, everything else the device
# does stays on its normal network. "Traffic only" (warp_tunnel_only):
# no DNS filtering, the device keeps its own resolver, and public DNS
# already answers keycloak-private with 10.x.
# ------------------------------------------------------------------------------

resource "cloudflare_zero_trust_device_custom_profile" "lab" {
  account_id  = local.account_id
  name        = "cf-wkc lab devices"
  description = "Split tunnel: only the ${local.lab} VPC"
  precedence  = 917
  match = join(" or ", concat(
    ["identity.service_token_uuid == \"${cloudflare_zero_trust_access_service_token.device.id}\""],
    [for e in compact([var.warp_user_email]) : "identity.email == \"${e}\""],
  ))
  enabled = true

  include = [
    {
      address     = data.aws_vpc.lab.cidr_block
      description = "${local.lab} VPC"
    },
  ]

  service_mode_v2 = {
    mode = "warp_tunnel_only"
  }

  allowed_to_leave = true
  switch_locked    = false
}
