# D2 lab, section 2: connectivity designs planned with the AWS provider and no AWS account (DECISIONS.md D-016).
# Nothing here is ever applied: the dummy credentials and skip_* settings stop the provider from calling AWS
# during plan, and apply would need a real account.
#   mode = "mesh":        n VPCs (10.1.0.0/16, 10.2.0.0/16, ...), a peering connection between every pair, and a
#                         route in each VPC's main route table for every peer
#   mode = "tgw":         the same n VPCs attached to one transit gateway in two AZs, with two transit gateway
#                         route tables in AWS's "isolated VPCs with shared services" pattern (VPC 0 is the shared
#                         services VPC), and one summary route (10.0.0.0/8) per VPC route table
#   mode = "privatelink": a provider VPC (an internal Network Load Balancer and an endpoint service) and a consumer
#                         VPC with the SAME CIDR, the consumer reaching the service through an interface endpoint,
#                         plus a gateway endpoint for S3 and interface endpoints for four AWS services
#   overlap = true:       (mesh) the last VPC reuses the first VPC's CIDR, which AWS documents peering cannot accept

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

variable "mode" {
  type    = string
  default = "mesh"
  validation {
    condition     = contains(["mesh", "tgw", "privatelink"], var.mode)
    error_message = "mode is mesh, tgw or privatelink."
  }
}

variable "n" {
  type    = number
  default = 4
}

variable "overlap" {
  type    = bool
  default = false
}

locals {
  azs    = ["eu-west-1a", "eu-west-1b"]
  nvpc   = var.mode == "privatelink" ? 0 : var.n
  cidrs  = [for i in range(local.nvpc) : (var.overlap && i == local.nvpc - 1) ? "10.1.0.0/16" : "10.${i + 1}.0.0/16"]
  pairs  = var.mode == "mesh" ? { for p in flatten([for i in range(local.nvpc) : [for j in range(i + 1, local.nvpc) : { a = i, b = j }]]) : "${p.a}-${p.b}" => p } : {}
  routes = merge([for k, p in local.pairs : { "${p.a}>${p.b}" = { from = p.a, to = p.b, pair = k }, "${p.b}>${p.a}" = { from = p.b, to = p.a, pair = k } }]...)
  tgw    = var.mode == "tgw" ? 1 : 0
}

# ---- mesh and tgw: n VPCs ----
resource "aws_vpc" "v" {
  count      = local.nvpc
  cidr_block = local.cidrs[count.index]
}

resource "aws_vpc_peering_connection" "p" {
  for_each    = local.pairs
  vpc_id      = aws_vpc.v[each.value.a].id
  peer_vpc_id = aws_vpc.v[each.value.b].id
  auto_accept = true
}

resource "aws_route" "peer" {
  for_each                  = local.routes
  route_table_id            = aws_vpc.v[each.value.from].main_route_table_id
  destination_cidr_block    = local.cidrs[each.value.to]
  vpc_peering_connection_id = aws_vpc_peering_connection.p[each.value.pair].id
}

# a small subnet per VPC per AZ for the transit gateway's network interfaces
resource "aws_subnet" "tgw" {
  count             = local.tgw * local.nvpc * 2
  vpc_id            = aws_vpc.v[floor(count.index / 2)].id
  cidr_block        = cidrsubnet(local.cidrs[floor(count.index / 2)], 12, count.index % 2)
  availability_zone = local.azs[count.index % 2]
}

resource "aws_ec2_transit_gateway" "t" {
  count                           = local.tgw
  default_route_table_association = "disable"
  default_route_table_propagation = "disable"
}

resource "aws_ec2_transit_gateway_vpc_attachment" "a" {
  count                                           = local.tgw * local.nvpc
  transit_gateway_id                              = aws_ec2_transit_gateway.t[0].id
  vpc_id                                          = aws_vpc.v[count.index].id
  subnet_ids                                      = [aws_subnet.tgw[2 * count.index].id, aws_subnet.tgw[2 * count.index + 1].id]
  transit_gateway_default_route_table_association = false
  transit_gateway_default_route_table_propagation = false
}

resource "aws_ec2_transit_gateway_route_table" "spokes" {
  count              = local.tgw
  transit_gateway_id = aws_ec2_transit_gateway.t[0].id
}

resource "aws_ec2_transit_gateway_route_table" "shared" {
  count              = local.tgw
  transit_gateway_id = aws_ec2_transit_gateway.t[0].id
}

# association: which route table looks up packets ARRIVING from an attachment (one per attachment)
resource "aws_ec2_transit_gateway_route_table_association" "a" {
  count                          = local.tgw * local.nvpc
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.a[count.index].id
  transit_gateway_route_table_id = count.index == 0 ? aws_ec2_transit_gateway_route_table.shared[0].id : aws_ec2_transit_gateway_route_table.spokes[0].id
}

# propagation: which route tables learn an attachment's CIDR (one or more per attachment)
resource "aws_ec2_transit_gateway_route_table_propagation" "to_shared" {
  count                          = local.tgw * local.nvpc
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.a[count.index].id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.shared[0].id
}

resource "aws_ec2_transit_gateway_route_table_propagation" "to_spokes" {
  count                          = local.tgw
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.a[0].id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.spokes[0].id
}

resource "aws_route" "tgw" {
  count                  = local.tgw * local.nvpc
  route_table_id         = aws_vpc.v[count.index].main_route_table_id
  destination_cidr_block = "10.0.0.0/8"
  transit_gateway_id     = aws_ec2_transit_gateway.t[0].id
  depends_on             = [aws_ec2_transit_gateway_vpc_attachment.a]
}

# ---- privatelink: provider and consumer with the same CIDR ----
locals {
  pl = var.mode == "privatelink" ? 1 : 0
}

resource "aws_vpc" "provider" {
  count      = local.pl
  cidr_block = "10.0.0.0/16"
}

resource "aws_vpc" "consumer" {
  count                = local.pl
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true # private DNS for interface endpoints needs both
}

resource "aws_subnet" "provider" {
  count             = local.pl * 2
  vpc_id            = aws_vpc.provider[0].id
  cidr_block        = cidrsubnet("10.0.0.0/16", 8, count.index)
  availability_zone = local.azs[count.index]
}

resource "aws_subnet" "consumer" {
  count             = local.pl * 2
  vpc_id            = aws_vpc.consumer[0].id
  cidr_block        = cidrsubnet("10.0.0.0/16", 8, count.index)
  availability_zone = local.azs[count.index]
}

resource "aws_lb" "nlb" {
  count              = local.pl
  name               = "d2-provider-nlb"
  load_balancer_type = "network"
  internal           = true
  subnets            = aws_subnet.provider[*].id
}

resource "aws_vpc_endpoint_service" "svc" {
  count                      = local.pl
  acceptance_required        = true
  network_load_balancer_arns = [aws_lb.nlb[0].arn]
}

resource "aws_security_group" "vpce" {
  count  = local.pl
  vpc_id = aws_vpc.consumer[0].id
  ingress {
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["10.0.0.0/16"]
  }
}

resource "aws_vpc_endpoint" "to_svc" {
  count              = local.pl
  vpc_id             = aws_vpc.consumer[0].id
  service_name       = aws_vpc_endpoint_service.svc[0].service_name
  vpc_endpoint_type  = "Interface"
  subnet_ids         = aws_subnet.consumer[*].id
  security_group_ids = [aws_security_group.vpce[0].id]
}

resource "aws_vpc_endpoint" "s3" {
  count             = local.pl
  vpc_id            = aws_vpc.consumer[0].id
  service_name      = "com.amazonaws.eu-west-1.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_vpc.consumer[0].main_route_table_id]
}

resource "aws_vpc_endpoint" "aws" {
  for_each            = local.pl == 1 ? toset(["ssm", "ssmmessages", "ec2messages", "sts"]) : toset([])
  vpc_id              = aws_vpc.consumer[0].id
  service_name        = "com.amazonaws.eu-west-1.${each.key}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = aws_subnet.consumer[*].id
  security_group_ids  = [aws_security_group.vpce[0].id]
  private_dns_enabled = true
}
