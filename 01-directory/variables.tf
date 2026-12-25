# ==============================================================================
# DOMAIN AND NETWORK NAMES
# ==============================================================================
#
#   dns_zone      the AD DNS domain the DC serves (inside the VPC only)
#   realm         the Kerberos realm: dns_zone in upper case
#   netbios       the short domain name Windows shows (MCLOUD\jsmith)
#   user_base_dn  where samba-tool creates the demo users and groups
#   vpc_name      02-servers finds the VPC by this Name tag
# ==============================================================================

variable "dns_zone" {
  description = "AD DNS zone / domain"
  type        = string
  default     = "mcloud.mikecloud.com"
}

variable "realm" {
  description = "Kerberos realm (dns_zone in upper case)"
  type        = string
  default     = "MCLOUD.MIKECLOUD.COM"
}

variable "netbios" {
  description = "NetBIOS short domain name"
  type        = string
  default     = "MCLOUD"
}

variable "user_base_dn" {
  description = "Base DN for the demo users and groups"
  type        = string
  default     = "CN=Users,DC=mcloud,DC=mikecloud,DC=com"
}

variable "vpc_name" {
  description = "Name tag of the lab VPC"
  type        = string
  default     = "cf-wkc-vpc"
}
