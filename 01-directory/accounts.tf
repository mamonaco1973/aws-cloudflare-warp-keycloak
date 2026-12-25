# ==============================================================================
# AD PASSWORDS, IN SECRETS MANAGER
# ==============================================================================
#
#   cf-wkc-admin-ad-credentials         MCLOUD\Admin, the domain admin
#   cf-wkc-<user>-ad-credentials        the four demo users; jsmith and
#                                       edavis are in apache-users
#   cf-wkc-svc-keycloak-ad-credentials  the account Keycloak binds to AD as
#
# recovery_window_in_days = 0: destroy deletes them at once, so the fixed
# names are free for the next build and nothing lingers for 7-30 days.
#
# Prefixed with cf-wkc- so they never collide with the secrets of the
# other mini-AD labs, which use the bare names.
# ==============================================================================

locals {
  demo_users = ["jsmith", "edavis", "rpatel", "akumar"]
}

# ------------------------------------------------------------------------------
# Administrator
# ------------------------------------------------------------------------------
# "_-" only: the module refuses a password that starts with a dash, and
# these two survive every shell and PowerShell quoting on the way.
# ------------------------------------------------------------------------------

resource "random_password" "admin" {
  length           = 24
  special          = true
  override_special = "_-"
}

resource "aws_secretsmanager_secret" "admin" {
  name                    = "cf-wkc-admin-ad-credentials"
  description             = "AD administrator (aws-cloudflare-warp-keycloak)"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "admin" {
  secret_id = aws_secretsmanager_secret.admin.id

  secret_string = jsonencode({
    username = "${var.netbios}\\Admin"
    password = random_password.admin.result
  })
}

# ------------------------------------------------------------------------------
# Demo users
# ------------------------------------------------------------------------------
# Typed by a person at Keycloak's login page, so no characters that a
# keyboard layout might mangle.
# ------------------------------------------------------------------------------

resource "random_password" "user" {
  for_each = toset(local.demo_users)

  length           = 20
  special          = true
  override_special = "!@#%"
  min_special      = 1
  min_upper        = 1
  min_lower        = 1
  min_numeric      = 1
}

resource "aws_secretsmanager_secret" "user" {
  for_each = toset(local.demo_users)

  name                    = "cf-wkc-${each.key}-ad-credentials"
  description             = "AD user ${each.key} (aws-cloudflare-warp-keycloak)"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "user" {
  for_each = toset(local.demo_users)

  secret_id = aws_secretsmanager_secret.user[each.key].id

  secret_string = jsonencode({
    username = "${var.netbios}\\${each.key}"
    password = random_password.user[each.key].result
  })
}

# ------------------------------------------------------------------------------
# Keycloak's LDAP bind account
# ------------------------------------------------------------------------------
# An ordinary AD user: any authenticated user can read the directory, so
# it needs no extra rights. samba-tool names the object after the given
# name and surname, hence CN=Keycloak Service. Letters and digits only:
# the password goes into Keycloak's realm JSON.
# ------------------------------------------------------------------------------

resource "random_password" "svc_keycloak" {
  length  = 24
  special = false
}

resource "aws_secretsmanager_secret" "svc_keycloak" {
  name                    = "cf-wkc-svc-keycloak-ad-credentials"
  description             = "Keycloak LDAP bind user (aws-cloudflare-warp-keycloak)"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "svc_keycloak" {
  secret_id = aws_secretsmanager_secret.svc_keycloak.id

  secret_string = jsonencode({
    username = "CN=Keycloak Service,${var.user_base_dn}"
    password = random_password.svc_keycloak.result
  })
}
