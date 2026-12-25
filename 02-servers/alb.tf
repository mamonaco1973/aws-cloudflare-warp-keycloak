# ==============================================================================
# ONE INTERNAL ALB: KEYCLOAK AND BOTH SITES
# ==============================================================================
#
#   host                          target
#   ----------------------------  ----------------------------------------
#   keycloak-private.<zone>   Keycloak :8080   (WARP devices, through the
#                                               tunnel's private route)
#   aws-saml.<zone>           Apache :80       (only via the tunnel)
#   aws-oidc.<zone>           Apache :80       (only via the tunnel)
#   anything else             404
#
# internal = true: private addresses only, so every name above resolves to
# 10.x, wherever it is looked up. HTTPS on :443 with one ACM certificate
# for all three names.
#
# Sharing one ALB does not open a path from Cloudflare to Keycloak.
# Cloudflare reaches this VPC only down the tunnel, and the tunnel's
# routes (tunnel.tf) name the two sites and nothing else; cloudflared sends
# each request with its own site's Host header, so the ALB can only route
# it to Apache.
# ==============================================================================

resource "aws_security_group" "alb" {
  name        = "cf-wkc-alb-sg"
  description = "Internal ALB: HTTPS from inside the VPC only"
  vpc_id      = data.aws_vpc.lab.id

  # The connector is in the VPC. Traffic from WARP devices reaches the
  # ALB from the connector's address too: cloudflared opens the
  # connection on the device's behalf.
  ingress {
    description = "HTTPS from the VPC"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [data.aws_vpc.lab.cidr_block]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [data.aws_vpc.lab.cidr_block]
  }

  tags = { Name = "cf-wkc-alb-sg" }
}

resource "aws_lb" "internal" {
  name               = "cf-wkc-internal"
  load_balancer_type = "application"
  internal           = true
  security_groups    = [aws_security_group.alb.id]
  subnets            = [local.subnet_a, local.subnet_b]

  tags = { Name = "cf-wkc-internal" }
}

# ------------------------------------------------------------------------------
# Target groups
# ------------------------------------------------------------------------------

resource "aws_lb_target_group" "keycloak" {
  name     = "cf-wkc-keycloak"
  port     = 8080
  protocol = "HTTP"
  vpc_id   = data.aws_vpc.lab.id

  # Keycloak reports readiness on its management port.
  health_check {
    port                = "9000"
    path                = "/health/ready"
    matcher             = "200"
    interval            = 15
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
}

resource "aws_lb_target_group_attachment" "keycloak" {
  target_group_arn = aws_lb_target_group.keycloak.arn
  target_id        = aws_instance.keycloak.id
  port             = 8080
}

resource "aws_lb_target_group" "web" {
  name     = "cf-wkc-web"
  port     = 80
  protocol = "HTTP"
  vpc_id   = data.aws_vpc.lab.id

  health_check {
    path                = "/health"
    matcher             = "200"
    interval            = 10
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_target_group_attachment" "web" {
  target_group_arn = aws_lb_target_group.web.arn
  target_id        = aws_instance.web.id
  port             = 80
}

# ------------------------------------------------------------------------------
# HTTPS listener
# ------------------------------------------------------------------------------
# cloudflared asks for each site's name (origin_server_name) and checks the
# certificate against it; browsers inside the VPC ask for Keycloak's.
# ------------------------------------------------------------------------------

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.internal.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09"
  certificate_arn   = aws_acm_certificate_validation.lab.certificate_arn

  default_action {
    type = "fixed-response"

    fixed_response {
      content_type = "text/plain"
      message_body = "Not found"
      status_code  = "404"
    }
  }
}

resource "aws_lb_listener_rule" "keycloak" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 10

  condition {
    host_header {
      values = [local.keycloak_fqdn]
    }
  }

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.keycloak.arn
  }
}

resource "aws_lb_listener_rule" "sites" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 20

  condition {
    host_header {
      values = [for s in local.sites : s.fqdn]
    }
  }

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.web.arn
  }
}
