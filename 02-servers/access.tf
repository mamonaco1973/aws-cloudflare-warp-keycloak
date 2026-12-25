# ==============================================================================
# CLOUDFLARE ACCESS: ONE PRIVATE KEYCLOAK, TWO WAYS
# ==============================================================================
#
#                    aws-saml.<zone>              aws-oidc.<zone>
#   Access login     type "saml"                  type "oidc"
#   Cloudflare gets  SSO URL, entity ID, and      auth, token and certs
#                    Keycloak's signing           URLs, client ID and
#                    certificate, pasted in       secret
#   who calls        only the browser             the browser (auth URL)
#   Keycloak                                      AND Cloudflare's servers
#                                                 (token URL)
#   result           signed in                    error at the callback
#
# Both admit the same AD group, apache-users, as Keycloak reports it:
# a SAML attribute "groups", or an OIDC claim "groups".
# ==============================================================================

# ==============================================================================
# LOGIN 1: SAML
# ==============================================================================
#
# issuer_url            Keycloak's entity ID for the realm (its realm URL)
# sso_target_url        where Cloudflare sends the browser with the
#                       AuthnRequest; the browser, inside the VPC, can
#                       reach it
# idp_public_certs      the certificate assertions must be signed with:
#                       Terraform's key (secrets.tf), base64 body only.
#                       Not metadata_url: Cloudflare would fetch that
#                       itself, and it cannot reach Keycloak.
# email_attribute_name  the "email" attribute Keycloak adds (the AD "mail"
#                       attribute, via the LDAP email mapper)
# attributes            keep "groups" in the identity, for the policy
# sign_request          off: Keycloak's client does not require signed
#                       AuthnRequests
# ==============================================================================

resource "cloudflare_zero_trust_access_identity_provider" "saml" {
  account_id = local.account_id
  name       = "Private Keycloak via SAML (cf-wkc lab)"
  type       = "saml"

  config = {
    issuer_url     = local.issuer
    sso_target_url = local.saml_sso_url
    idp_public_certs = [
      replace(replace(trimspace(tls_self_signed_cert.saml.cert_pem),
      "/-----(BEGIN|END) CERTIFICATE-----/", ""), "\n", "")
    ]
    email_attribute_name = "email"
    attributes           = ["groups"]
    sign_request         = false
  }
}

resource "cloudflare_zero_trust_access_policy" "saml_group" {
  account_id = local.account_id
  name       = "cf-wkc: SAML groups = ${var.gate_group}"
  decision   = "allow"

  include = [
    {
      saml = {
        identity_provider_id = cloudflare_zero_trust_access_identity_provider.saml.id
        attribute_name       = "groups"
        attribute_value      = var.gate_group
      }
    },
  ]
}

# ==============================================================================
# LOGIN 2: GENERIC OPENID CONNECT
# ==============================================================================
#
# The same realm's OIDC endpoints. auth_url works: the browser follows it
# and signs in. token_url is the problem: after the browser brings the
# authorization code back to the callback, Cloudflare's servers call it
# to exchange the code for tokens, and keycloak-private.<zone>
# resolves to 10.x. certs_url (the signing keys) is out of reach too.
# ==============================================================================

resource "cloudflare_zero_trust_access_identity_provider" "oidc" {
  account_id = local.account_id
  name       = "Private Keycloak via OIDC (cf-wkc lab)"
  type       = "oidc"

  config = {
    client_id     = local.oidc_client_id
    client_secret = random_password.oidc_client.result
    auth_url      = "${local.oidc_base}/auth"
    token_url     = "${local.oidc_base}/token"
    certs_url     = "${local.oidc_base}/certs"
    scopes        = ["openid", "email", "profile"]
    claims        = ["groups"]
    pkce_enabled  = true
  }
}

resource "cloudflare_zero_trust_access_policy" "oidc_group" {
  account_id = local.account_id
  name       = "cf-wkc: OIDC claim groups = ${var.gate_group}"
  decision   = "allow"

  include = [
    {
      oidc = {
        identity_provider_id = cloudflare_zero_trust_access_identity_provider.oidc.id
        claim_name           = "groups"
        claim_value          = var.gate_group
      }
    },
  ]
}

# ==============================================================================
# THE APPLICATIONS, ONE PER SITE, EACH WITH ITS OWN LOGIN
# ==============================================================================
#
# allowed_idps lists a single login and auto_redirect_to_identity skips
# Access's "choose a login" page, so each site goes straight to Keycloak
# the one way it is meant to. aud is generated by Cloudflare; tunnel.tf
# gives it to cloudflared, which then accepts only this app's tokens.
# ==============================================================================

locals {
  access = {
    aws-saml = {
      idp    = cloudflare_zero_trust_access_identity_provider.saml.id
      policy = cloudflare_zero_trust_access_policy.saml_group.id
    }
    aws-oidc = {
      idp    = cloudflare_zero_trust_access_identity_provider.oidc.id
      policy = cloudflare_zero_trust_access_policy.oidc_group.id
    }
  }
}

resource "cloudflare_zero_trust_access_application" "lab" {
  for_each = local.sites

  account_id = local.account_id
  name       = "cf-wkc ${each.key}"
  type       = "self_hosted"
  domain     = each.value.fqdn

  allowed_idps              = [local.access[each.key].idp]
  auto_redirect_to_identity = true
  session_duration          = "8h"
  app_launcher_visible      = false

  policies = [
    {
      id         = local.access[each.key].policy
      precedence = 1
    },
  ]
}
