# ==============================================================================
# VPC
# ==============================================================================
#
#   public     10.0.0.128/26  the NAT gateway, and nothing else
#   private-a  10.0.0.0/26    every instance (DC, Keycloak, web,
#                             connector) and the internal ALB
#   private-b  10.0.0.64/26   the internal ALB's second subnet (an ALB, even
#                             an internal one, needs two Availability Zones)
#
# No instance has a public IP and no security group admits the internet.
# The NAT gateway is the only way out: packages, SSM, and cloudflared's
# outbound tunnel. Nothing comes in except down that tunnel.
#
# One NAT gateway keeps the cost down; production would run one per AZ.
# ==============================================================================

resource "aws_vpc" "lab" {
  cidr_block           = "10.0.0.0/24"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = var.vpc_name }
}

resource "aws_internet_gateway" "lab" {
  vpc_id = aws_vpc.lab.id

  tags = { Name = "cf-wkc-igw" }
}

resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.lab.id
  cidr_block              = "10.0.0.128/26"
  map_public_ip_on_launch = false
  availability_zone_id    = "use1-az4"

  tags = { Name = "cf-wkc-public" }
}

resource "aws_subnet" "private_a" {
  vpc_id                  = aws_vpc.lab.id
  cidr_block              = "10.0.0.0/26"
  map_public_ip_on_launch = false
  availability_zone_id    = "use1-az4"

  tags = { Name = "cf-wkc-private-a" }
}

resource "aws_subnet" "private_b" {
  vpc_id                  = aws_vpc.lab.id
  cidr_block              = "10.0.0.64/26"
  map_public_ip_on_launch = false
  availability_zone_id    = "use1-az6"

  tags = { Name = "cf-wkc-private-b" }
}

# ==============================================================================
# NAT EGRESS
# ==============================================================================

resource "aws_eip" "nat" {
  domain = "vpc"

  tags = { Name = "cf-wkc-nat-eip" }

  depends_on = [aws_internet_gateway.lab]
}

resource "aws_nat_gateway" "nat" {
  subnet_id     = aws_subnet.public.id
  allocation_id = aws_eip.nat.id

  tags = { Name = "cf-wkc-nat" }
}

# ==============================================================================
# ROUTES
# ==============================================================================

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.lab.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.lab.id
  }

  tags = { Name = "cf-wkc-public-rt" }
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.lab.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.nat.id
  }

  tags = { Name = "cf-wkc-private-rt" }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "private_a" {
  subnet_id      = aws_subnet.private_a.id
  route_table_id = aws_route_table.private.id
}

resource "aws_route_table_association" "private_b" {
  subnet_id      = aws_subnet.private_b.id
  route_table_id = aws_route_table.private.id
}
