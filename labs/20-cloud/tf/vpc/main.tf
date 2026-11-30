# D1 lab, section 2: a three-AZ VPC with public, private and data tiers, planned with the AWS provider and no
# AWS account. The dummy credentials and skip_* settings stop the provider from calling AWS during plan; nothing
# here is ever applied (apply would need a real account and would fail).
#   nat_per_az = true:  one NAT gateway (and Elastic IP, and private route table) per AZ
#   nat_per_az = false: one NAT gateway shared by all AZs
#   bad = true:         three extra subnets: one overlapping a private subnet, one outside the VPC's CIDR, one /29
#                       (smaller than AWS's /28 minimum)
#   malformed = CIDR:   one more subnet with that CIDR (the lab passes 10.20.40.5/24, host bits set), which the
#                       provider's validation rejects at plan time. It comes from a variable because a literal
#                       invalid CIDR fails validation even in a resource with count = 0 (seen in run 3).

terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.74.0"
    }
  }
}

provider "aws" {
  region                      = "eu-west-1"
  access_key                  = "lab-not-a-key"
  secret_key                  = "lab-not-a-secret"
  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
  skip_region_validation      = true
}

variable "nat_per_az" {
  type    = bool
  default = true
}

variable "bad" {
  type    = bool
  default = false
}

variable "malformed" {
  type    = string
  default = ""
}

locals {
  azs       = ["eu-west-1a", "eu-west-1b", "eu-west-1c"]
  cidrs     = cidrsubnets("10.20.0.0/16", 3, 3, 3, 8, 8, 8, 8, 8, 8)
  private   = slice(local.cidrs, 0, 3)
  public    = slice(local.cidrs, 3, 6)
  data      = slice(local.cidrs, 6, 9)
  nat_count = var.nat_per_az ? 3 : 1
}

resource "aws_vpc" "main" {
  cidr_block                       = "10.20.0.0/16"
  assign_generated_ipv6_cidr_block = true
  enable_dns_hostnames             = true
}

resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.main.id
}

resource "aws_egress_only_internet_gateway" "eigw" {
  vpc_id = aws_vpc.main.id
}

resource "aws_subnet" "public" {
  count                   = 3
  vpc_id                  = aws_vpc.main.id
  cidr_block              = local.public[count.index]
  availability_zone       = local.azs[count.index]
  ipv6_cidr_block         = cidrsubnet(aws_vpc.main.ipv6_cidr_block, 8, count.index)
  map_public_ip_on_launch = true
}

resource "aws_subnet" "private" {
  count             = 3
  vpc_id            = aws_vpc.main.id
  cidr_block        = local.private[count.index]
  availability_zone = local.azs[count.index]
  ipv6_cidr_block   = cidrsubnet(aws_vpc.main.ipv6_cidr_block, 8, 3 + count.index)
}

resource "aws_subnet" "data" {
  count             = 3
  vpc_id            = aws_vpc.main.id
  cidr_block        = local.data[count.index]
  availability_zone = local.azs[count.index]
}

# public: a default route to the internet gateway is what makes these subnets public
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }
  route {
    ipv6_cidr_block = "::/0"
    gateway_id      = aws_internet_gateway.igw.id
  }
}

resource "aws_route_table_association" "public" {
  count          = 3
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

resource "aws_eip" "nat" {
  count  = local.nat_count
  domain = "vpc"
}

resource "aws_nat_gateway" "nat" {
  count         = local.nat_count
  allocation_id = aws_eip.nat[count.index].id
  subnet_id     = aws_subnet.public[count.index].id
}

# private: IPv4 out through a NAT gateway, IPv6 out through the egress-only internet gateway
resource "aws_route_table" "private" {
  count  = local.nat_count
  vpc_id = aws_vpc.main.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.nat[count.index].id
  }
  route {
    ipv6_cidr_block        = "::/0"
    egress_only_gateway_id = aws_egress_only_internet_gateway.eigw.id
  }
}

resource "aws_route_table_association" "private" {
  count          = 3
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private[var.nat_per_az ? count.index : 0].id
}

# data: no default route at all
resource "aws_route_table" "data" {
  vpc_id = aws_vpc.main.id
}

resource "aws_route_table_association" "data" {
  count          = 3
  subnet_id      = aws_subnet.data[count.index].id
  route_table_id = aws_route_table.data.id
}

# a broken design that plan accepts: 10.20.40.0/24 lies inside the second private /19, 10.99.0.0/24 outside the VPC,
# 10.20.104.0/29 is below the /28 minimum
resource "aws_subnet" "bad" {
  count             = var.bad ? 3 : 0
  vpc_id            = aws_vpc.main.id
  cidr_block        = ["10.20.40.0/24", "10.99.0.0/24", "10.20.104.0/29"][count.index]
  availability_zone = local.azs[0]
}

# a malformed block, which the provider's own validation rejects at plan time
resource "aws_subnet" "malformed" {
  count             = var.malformed == "" ? 0 : 1
  vpc_id            = aws_vpc.main.id
  cidr_block        = var.malformed
  availability_zone = local.azs[0]
}
