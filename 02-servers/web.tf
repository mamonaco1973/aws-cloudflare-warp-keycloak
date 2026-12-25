# ==============================================================================
# THE SITES' BACKEND: APACHE
# ==============================================================================
#
# One small Ubuntu 26.04 instance serves both sites. The internal ALB
# sends it aws-saml and aws-oidc alike; the page reads the Host header to
# say which site it is and which Access login that site uses, and shows
# who Access signed in. Plain HTTP from the ALB: TLS ends at the ALB, and
# this hop never leaves the VPC.
#
# No inbound rule except port 80 from the ALB; Session Manager for
# debugging.
# ==============================================================================

resource "aws_security_group" "web" {
  name        = "cf-wkc-web-sg"
  description = "Apache: HTTP from the internal ALB only"
  vpc_id      = data.aws_vpc.lab.id

  ingress {
    description     = "HTTP from the ALB"
    from_port       = 80
    to_port         = 80
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "cf-wkc-web-sg" }
}

resource "aws_instance" "web" {
  ami                    = data.aws_ssm_parameter.ubuntu_26_04.value
  instance_type          = "t3.micro"
  subnet_id              = local.subnet_a
  vpc_security_group_ids = [aws_security_group.web.id]
  iam_instance_profile   = aws_iam_instance_profile.instance["web"].name

  root_block_device {
    volume_type = "gp3"
    volume_size = 8
  }

  metadata_options {
    http_tokens = "required"
  }

  user_data_replace_on_change = true

  user_data = templatefile("${path.module}/scripts/web.sh.tpl", {
    saml_fqdn = local.sites["aws-saml"].fqdn
    keycloak  = local.keycloak_fqdn
  })

  lifecycle {
    ignore_changes = [ami]
  }

  tags = { Name = "cf-wkc-web" }
}
