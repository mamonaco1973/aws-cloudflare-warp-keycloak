# ==============================================================================
# KEYCLOAK'S SECRETS
# ==============================================================================
#
#   cf-wkc-keycloak-admin        the master realm's bootstrap "admin" user
#   cf-wkc-oidc-client-secret    the OIDC client's secret, which Cloudflare
#                               also holds (access.tf)
#   cf-wkc-saml-signing-key      the private key Keycloak signs SAML
#                               assertions with
#
# The Keycloak host reads them from Secrets Manager at boot, so none of
# them is in its user data (which anyone allowed
# ec2:DescribeInstanceAttribute can read). They are in Terraform state, as
# every secret Terraform makes is: keep the state private.
#
# recovery_window_in_days = 0 lets destroy remove them at once.
# ==============================================================================

resource "random_password" "keycloak_admin" {
  length  = 24
  special = false
}

resource "random_password" "oidc_client" {
  length  = 40
  special = false
}

resource "aws_secretsmanager_secret" "keycloak_admin" {
  name                    = "cf-wkc-keycloak-admin"
  description             = "Keycloak master-realm admin (aws-cloudflare-warp-keycloak)"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "keycloak_admin" {
  secret_id = aws_secretsmanager_secret.keycloak_admin.id

  secret_string = jsonencode({
    username = "admin"
    password = random_password.keycloak_admin.result
  })
}

resource "aws_secretsmanager_secret" "oidc_client" {
  name                    = "cf-wkc-oidc-client-secret"
  description             = "Keycloak OIDC client secret for Cloudflare Access"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "oidc_client" {
  secret_id = aws_secretsmanager_secret.oidc_client.id

  secret_string = jsonencode({
    client_id     = local.oidc_client_id
    client_secret = random_password.oidc_client.result
  })
}

# ==============================================================================
# THE SAML SIGNING KEY
# ==============================================================================
#
# Cloudflare checks every assertion against a certificate it is given
# when the login is set up; it never fetches one from Keycloak (it could
# not: Keycloak is private). So Terraform makes the key pair, hands the
# certificate to Cloudflare (access.tf) and the private key to Keycloak,
# which installs it as the realm's highest-priority RS256 key.
#
# Ten years, self-signed: a SAML signing certificate is trusted because it
# was pinned, not because a CA vouches for it.
# ==============================================================================

resource "tls_private_key" "saml" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "saml" {
  private_key_pem       = tls_private_key.saml.private_key_pem
  validity_period_hours = 87600

  subject {
    common_name  = "${var.realm_name} SAML signing (${local.keycloak_fqdn})"
    organization = local.lab
  }

  allowed_uses = ["digital_signature"]
}

resource "aws_secretsmanager_secret" "saml_key" {
  name                    = "cf-wkc-saml-signing-key"
  description             = "Keycloak SAML signing key (aws-cloudflare-warp-keycloak)"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "saml_key" {
  secret_id = aws_secretsmanager_secret.saml_key.id

  secret_string = jsonencode({
    private_key = tls_private_key.saml.private_key_pem_pkcs8
    certificate = tls_self_signed_cert.saml.cert_pem
  })
}
