# D1 lab, section 1: a CIDR plan computed by Terraform's own functions. No provider: only outputs.
# Three Availability Zones, three tiers each: a /19 private subnet per AZ (room for EKS pod addresses), a /24
# public subnet and a /24 data subnet, from a /16 VPC; and /64 IPv6 subnets from a /56 (the AWS documentation's
# example block, 2001:db8::/32 being the documentation range).

variable "vpc_cidr" {
  type    = string
  default = "10.20.0.0/16"
}

variable "ipv6_cidr" {
  type    = string
  default = "2001:db8:1234:1a00::/56"
}

locals {
  # cidrsubnets() allocates consecutive ranges in argument order, each aligned to its own size
  small_first = cidrsubnets(var.vpc_cidr, 8, 8, 8, 3, 3, 3, 8, 8, 8) # public /24s, private /19s, data /24s
  large_first = cidrsubnets(var.vpc_cidr, 3, 3, 3, 8, 8, 8, 8, 8, 8) # private /19s, public /24s, data /24s
  ipv6        = [for i in range(9) : cidrsubnet(var.ipv6_cidr, 8, i)]
}

output "small_first" { value = local.small_first }
output "large_first" { value = local.large_first }
output "ipv6" { value = local.ipv6 }
