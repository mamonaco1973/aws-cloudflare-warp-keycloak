# ==============================================================================
# THE CERTIFICATE AND KEYCLOAK'S NAME, ALL IN THE CLOUDFLARE ZONE
# ==============================================================================
#
#   keycloak-private.<zone>  DNS-ONLY CNAME to the internal ALB: public DNS
#                            answers with the ALB's 10.x addresses
#   aws-saml / aws-oidc      proxied CNAMEs to the tunnel (tunnel.tf)
#
# One ACM certificate covers all three names, validated through DNS-only
# records in the same zone.
#
# Public certificate, private ALB: ACM only checks that the names' owner
# approved them, not where they are used. That is what lets a WARP
# device's browser trust Keycloak with no private CA.
# ==============================================================================

resource "aws_acm_certificate" "lab" {
  domain_name = local.keycloak_fqdn
  subject_alternative_names = [
    local.sites["aws-saml"].fqdn,
    local.sites["aws-oidc"].fqdn,
  ]
  validation_method = "DNS"

  tags = { Name = "cf-wkc-cert" }

  lifecycle {
    create_before_destroy = true
  }
}

# ------------------------------------------------------------------------------
# Validation records
# ------------------------------------------------------------------------------
# DNS-only: a proxied record is answered with Cloudflare addresses and ACM
# would wait forever. ACM gives absolute names with a trailing dot;
# Cloudflare stores them without, so the dot is trimmed or every plan
# would show a change.
# ------------------------------------------------------------------------------

resource "cloudflare_dns_record" "cert_validation" {
  for_each = {
    for dvo in aws_acm_certificate.lab.domain_validation_options :
    dvo.domain_name => dvo
  }

  zone_id = data.cloudflare_zone.cf.zone_id
  name    = trimsuffix(each.value.resource_record_name, ".")
  type    = each.value.resource_record_type
  content = trimsuffix(each.value.resource_record_value, ".")
  ttl     = 300
  proxied = false
  comment = "ACM validation for ${each.key} (${local.lab})"
}

resource "aws_acm_certificate_validation" "lab" {
  certificate_arn         = aws_acm_certificate.lab.arn
  validation_record_fqdns = [for r in cloudflare_dns_record.cert_validation : r.name]

  timeouts {
    create = "30m"
  }
}

# ------------------------------------------------------------------------------
# Keycloak's name: public, with a private answer
# ------------------------------------------------------------------------------
# proxied = false is the point. A proxied record would make Cloudflare's
# edge answer for the name and try to reach the origin itself; DNS-only
# just hands every resolver the ALB's name, which resolves to 10.x.
# Cloudflare's servers can look Keycloak up; they cannot connect to what
# they get.
# ------------------------------------------------------------------------------

resource "cloudflare_dns_record" "keycloak" {
  zone_id = data.cloudflare_zone.cf.zone_id
  name    = local.keycloak_fqdn
  type    = "CNAME"
  content = aws_lb.internal.dns_name
  ttl     = 300
  proxied = false
  comment = "Keycloak, DNS-only to the internal ALB (${local.lab})"
}
