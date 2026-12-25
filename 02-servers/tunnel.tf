# ==============================================================================
# CLOUDFLARE TUNNEL
# ==============================================================================
#
# config_src = "cloudflare": the routing rules live at Cloudflare (the
# _config resource below), so the connector needs only the tunnel token.
# cloudflared dials out from the VPC and Cloudflare sends requests back
# down those connections; the tunnel itself has no address.
# ==============================================================================

resource "cloudflare_zero_trust_tunnel_cloudflared" "lab" {
  account_id = local.account_id
  name       = "cf-wkc"
  config_src = "cloudflare"
}

# The token cloudflared starts with. Anyone holding it can run a connector
# for this tunnel, so it reaches the connector through SSM Parameter Store
# (connector.tf), not user data.
data "cloudflare_zero_trust_tunnel_cloudflared_token" "lab" {
  account_id = local.account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.lab.id
}

# ==============================================================================
# ROUTES: THE TWO SITES AND NOTHING ELSE
# ==============================================================================
#
#   aws-saml.<zone>  ->  https://<internal ALB>
#   aws-oidc.<zone>  ->  https://<internal ALB>
#   anything else       ->  404
#
# This is the whole of Cloudflare's way into the VPC. There is no route
# for Keycloak's name and no private-network (WARP) route for the VPC's
# addresses, so nothing at Cloudflare, its login servers included, can
# open a connection to Keycloak. That is the point of the lab: the OIDC
# login would need exactly that.
#
# For each rule:
#   origin_server_name  the name cloudflared asks the ALB for (SNI) and
#                       checks its certificate against; the ALB's own DNS
#                       name is not on the certificate. TLS verification
#                       stays on.
#   access              cloudflared also checks the Access token for THAT
#                       site's application, so a request that skipped
#                       Access, or carries the other site's token, is
#                       refused at the connector too.
# ==============================================================================

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "lab" {
  account_id = local.account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.lab.id

  config = {
    ingress = concat(
      [
        for site, v in local.sites : {
          hostname = v.fqdn
          service  = "https://${aws_lb.internal.dns_name}"
          origin_request = {
            origin_server_name = v.fqdn
            access = {
              required  = true
              team_name = local.team_name
              aud_tag   = [cloudflare_zero_trust_access_application.lab[site].aud]
            }
          }
        }
      ],
      [
        {
          service = "http_status:404"
        },
      ],
    )
  }
}

# ==============================================================================
# THE PUBLIC NAMES
# ==============================================================================
#
# <site>.<zone> CNAME <tunnel id>.cfargotunnel.com, proxied: Cloudflare's
# edge answers for the name and sends the request down the tunnel.
# ==============================================================================

resource "cloudflare_dns_record" "site" {
  for_each = local.sites

  zone_id = data.cloudflare_zone.cf.zone_id
  name    = each.value.fqdn
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.lab.id}.cfargotunnel.com"
  ttl     = 1
  proxied = true
  comment = "${each.key} (${local.lab})"
}
