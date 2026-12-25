# ==============================================================================
# INSTANCE ROLES
# ==============================================================================
#
# Every instance gets Session Manager (none has SSH, a public IP or an
# inbound rule from outside the VPC). Beyond that, each reads only the
# secrets it needs:
#
#   keycloak   its three secrets and the svc-keycloak bind password
#   web        nothing
#   connector  the tunnel token parameter (connector.tf)
# ==============================================================================

resource "random_id" "iam_suffix" {
  byte_length = 3
}

locals {
  roles = {
    keycloak = [
      aws_secretsmanager_secret.keycloak_admin.arn,
      aws_secretsmanager_secret.oidc_client.arn,
      aws_secretsmanager_secret.saml_key.arn,
      data.aws_secretsmanager_secret.ad["svc-keycloak"].arn,
    ]
    web = []
  }
}

resource "aws_iam_role" "instance" {
  for_each = local.roles

  name = "cf-wkc-${each.key}-${random_id.iam_suffix.hex}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ssm" {
  for_each = local.roles

  role       = aws_iam_role.instance[each.key].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "secrets" {
  for_each = { for k, v in local.roles : k => v if length(v) > 0 }

  name = "read-lab-secrets"
  role = aws_iam_role.instance[each.key].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue"]
      Resource = each.value
    }]
  })
}

resource "aws_iam_instance_profile" "instance" {
  for_each = local.roles

  name = "cf-wkc-${each.key}-${random_id.iam_suffix.hex}"
  role = aws_iam_role.instance[each.key].name
}
