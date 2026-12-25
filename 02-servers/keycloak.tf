# ==============================================================================
# KEYCLOAK
# ==============================================================================
#
# Ubuntu 26.04 in a private subnet running the official Keycloak
# container, reachable only through the internal ALB (HTTP 8080 for the
# app, 9000 for health). Its name, keycloak-private.<zone>, is in
# public DNS but resolves to the ALB's 10.x addresses: anyone can look it
# up, only something inside the VPC can connect.
#
# At first boot (scripts/keycloak.sh) it:
#   - reads its secrets and the svc-keycloak bind password
#   - pins the domain controller's LDAPS certificate as its trust store
#   - starts Keycloak with --import-realm (scripts/realm.json.tpl): the
#     realm, LDAP federation to mini-AD, and the two Cloudflare clients.
#     The SAML client gets no default client scopes: the realm's role_list
#     scope adds a second role-list mapper ("Role"), Keycloak applies only
#     one per client, and which one is not fixed, so the "groups"
#     attribute Access's policy needs would sometimes be missing.
#   - installs Terraform's SAML signing key as the realm's active key
# ==============================================================================

resource "aws_security_group" "keycloak" {
  name        = "cf-wkc-keycloak-sg"
  description = "Keycloak: HTTP and health from the internal ALB only"
  vpc_id      = data.aws_vpc.lab.id

  ingress {
    description     = "Keycloak HTTP from the ALB"
    from_port       = 8080
    to_port         = 8080
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }

  ingress {
    description     = "Keycloak health from the ALB"
    from_port       = 9000
    to_port         = 9000
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "cf-wkc-keycloak-sg" }
}

locals {
  realm_json = templatefile("${path.module}/scripts/realm.json.tpl", {
    realm          = var.realm_name
    oidc_client_id = local.oidc_client_id
    callback       = local.callback
    ldap_url       = "ldaps://${local.dc_fqdn}:636"
    user_base_dn   = var.user_base_dn
    gate_group     = var.gate_group
  })
}

resource "aws_instance" "keycloak" {
  ami                    = data.aws_ssm_parameter.ubuntu_26_04.value
  instance_type          = "t3.medium"
  subnet_id              = local.subnet_a
  vpc_security_group_ids = [aws_security_group.keycloak.id]
  iam_instance_profile   = aws_iam_instance_profile.instance["keycloak"].name

  root_block_device {
    volume_type = "gp3"
    volume_size = 16
  }

  metadata_options {
    http_tokens = "required"
  }

  # Gzipped: with the realm JSON inside, the script is close to the 16 KB
  # user-data limit. cloud-init unpacks it.
  user_data_base64 = base64gzip(templatefile("${path.module}/scripts/keycloak.sh", {
    keycloak_version = var.keycloak_version
    keycloak_url     = local.keycloak_url
    realm            = var.realm_name
    dc_fqdn          = local.dc_fqdn
    region           = data.aws_region.current.region
    realm_json_b64   = base64encode(local.realm_json)
    oidc_client_id   = local.oidc_client_id
    admin_secret     = aws_secretsmanager_secret.keycloak_admin.name
    client_secret    = aws_secretsmanager_secret.oidc_client.name
    saml_key_secret  = aws_secretsmanager_secret.saml_key.name
    bind_secret      = data.aws_secretsmanager_secret.ad["svc-keycloak"].name
  }))

  user_data_replace_on_change = true

  # The secret values and the role's permission to read them must exist
  # before the first boot.
  depends_on = [
    aws_secretsmanager_secret_version.keycloak_admin,
    aws_secretsmanager_secret_version.oidc_client,
    aws_secretsmanager_secret_version.saml_key,
    aws_iam_role_policy.secrets,
  ]

  lifecycle {
    ignore_changes = [ami]
  }

  tags = { Name = "cf-wkc-keycloak" }
}
