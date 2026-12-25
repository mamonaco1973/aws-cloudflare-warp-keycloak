# ==============================================================================
# THE TUNNEL TOKEN, IN SSM PARAMETER STORE
# ==============================================================================
#
# The connector needs the tunnel token to start. User data would be the
# easy way to hand it over, but anyone allowed ec2:DescribeInstanceAttribute
# can read user data. A SecureString parameter is encrypted with the
# account's aws/ssm key and readable only by principals granted
# ssm:GetParameter on it: here, just the connector's role.
#
# The token is still in Terraform state, as every secret Terraform makes
# is. Keep the state private.
# ==============================================================================

resource "aws_ssm_parameter" "tunnel_token" {
  name  = "/cf-wkc/tunnel-token"
  type  = "SecureString"
  value = data.cloudflare_zero_trust_tunnel_cloudflared_token.lab.token

  tags = {
    Name = "cf-wkc-tunnel-token"
  }
}

# ==============================================================================
# CONNECTOR ROLE
# ==============================================================================
#
# SSM Session Manager for debugging, plus reading that one parameter.
# Decrypting with the AWS managed aws/ssm key needs no KMS permission in
# the role: the key's own policy allows any principal in the account to
# use it through SSM.
# ==============================================================================

resource "aws_iam_role" "connector" {
  name = "cf-wkc-connector-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "connector_ssm" {
  role       = aws_iam_role.connector.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "connector_token" {
  name = "read-tunnel-token"
  role = aws_iam_role.connector.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "ssm:GetParameter"
      Resource = aws_ssm_parameter.tunnel_token.arn
    }]
  })
}

resource "aws_iam_instance_profile" "connector" {
  name = "cf-wkc-connector-profile"
  role = aws_iam_role.connector.name
}

# ==============================================================================
# CONNECTOR
# ==============================================================================
#
# One Ubuntu 26.04 instance running cloudflared in Docker, in a private
# subnet with no public IP and no inbound rule. At boot it reads the token
# from SSM, installs Docker and Compose, and starts the cloudflared
# container from /opt/cloudflared/compose.yaml; cloudflared then dials
# Cloudflare through the NAT gateway (which also carries the image pull
# from Docker Hub).
#
# One connector is a single point of failure. For high availability run
# two or more with the same token, in different Availability Zones:
# Cloudflare spreads requests across every connector of a tunnel.
# ==============================================================================

resource "aws_instance" "connector" {
  ami                    = data.aws_ssm_parameter.ubuntu_26_04.value
  instance_type          = "t3.micro"
  subnet_id              = local.subnet_a
  vpc_security_group_ids = [aws_security_group.connector.id]
  iam_instance_profile   = aws_iam_instance_profile.connector.name

  root_block_device {
    volume_type = "gp3"
    volume_size = 8
  }

  metadata_options {
    http_tokens = "required"
  }

  user_data_replace_on_change = true

  # Only the parameter's name goes in user data, never the token.
  user_data = templatefile("${path.module}/scripts/connector.sh.tpl", {
    token_parameter     = aws_ssm_parameter.tunnel_token.name
    cloudflared_version = var.cloudflared_version
  })

  tags = {
    Name = "cf-wkc-connector"
  }

  # The role policy for the token must exist before the first boot.
  depends_on = [aws_iam_role_policy.connector_token]

  lifecycle {
    ignore_changes = [ami]
  }
}

# ==============================================================================
# CONNECTOR SECURITY GROUP
# ==============================================================================
#
# No inbound rule at all: cloudflared only dials out, to Cloudflare on
# 7844 through the NAT gateway, and to the internal ALB on 443.
# ==============================================================================

resource "aws_security_group" "connector" {
  name        = "cf-wkc-connector-sg"
  description = "cloudflared connector, outbound only"
  vpc_id      = data.aws_vpc.lab.id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "cf-wkc-connector-sg" }
}
