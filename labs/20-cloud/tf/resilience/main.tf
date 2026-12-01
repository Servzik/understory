# D10 lab, section 1: a two-Region warm-standby layout planned with the AWS provider and no AWS account
# (DECISIONS.md D-016). Nothing is ever applied. IDs are fictional.
#   primary (eu-west-1):   an Auto Scaling group across three AZs sized for static stability (it can lose an AZ
#                          without launching anything), behind an ALB
#   standby (eu-central-1): the same, scaled down (warm standby), behind its own ALB
#   Route 53 failover records with a health check on the primary; a DynamoDB global table replicated to both Regions
#   var.desired_over_max: desired capacity above the group's maximum (EC2 Auto Scaling refuses that)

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

provider "aws" {
  alias                       = "standby"
  region                      = "eu-central-1"
  access_key                  = "lab-not-a-key"
  secret_key                  = "lab-not-a-secret"
  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
  skip_region_validation      = true
}

variable "desired_over_max" {
  type    = bool
  default = false
}

locals {
  # the load needs 4 instances; with 3 AZs, static stability needs 4 / (3 - 1) = 2 per AZ, 6 in all (d10.py computes this)
  primary = { min = 6, desired = var.desired_over_max ? 9 : 6, max = 6 }
  standby = { min = 3, desired = 3, max = 6 }
  subnets = {
    primary = ["subnet-0aaaaaaaaaaaaaaa1", "subnet-0aaaaaaaaaaaaaaa2", "subnet-0aaaaaaaaaaaaaaa3"]
    standby = ["subnet-0bbbbbbbbbbbbbbb1", "subnet-0bbbbbbbbbbbbbbb2", "subnet-0bbbbbbbbbbbbbbb3"]
  }
  ami = { primary = "ami-0aaaaaaaaaaaaaaa0", standby = "ami-0bbbbbbbbbbbbbbb0" } # fictional
}

# ---- primary Region ----
resource "aws_launch_template" "primary" {
  name_prefix   = "lab-app-"
  image_id      = local.ami.primary
  instance_type = "m7g.large"
}

resource "aws_lb_target_group" "primary" {
  name        = "lab-app-primary"
  port        = 8080
  protocol    = "HTTP"
  vpc_id      = "vpc-0aaaaaaaaaaaaaaa0"
  target_type = "instance"
  health_check {
    path = "/healthz"
  }
}

resource "aws_autoscaling_group" "primary" {
  name                = "lab-app-primary"
  min_size            = local.primary.min
  desired_capacity    = local.primary.desired
  max_size            = local.primary.max
  vpc_zone_identifier = local.subnets.primary
  target_group_arns   = [aws_lb_target_group.primary.arn]
  health_check_type   = "ELB"
  launch_template {
    id      = aws_launch_template.primary.id
    version = "$Latest"
  }
}

resource "aws_lb" "primary" {
  name               = "lab-app-primary"
  load_balancer_type = "application"
  subnets            = local.subnets.primary
}

# ---- standby Region (warm standby) ----
resource "aws_launch_template" "standby" {
  provider      = aws.standby
  name_prefix   = "lab-app-"
  image_id      = local.ami.standby
  instance_type = "m7g.large"
}

resource "aws_lb_target_group" "standby" {
  provider    = aws.standby
  name        = "lab-app-standby"
  port        = 8080
  protocol    = "HTTP"
  vpc_id      = "vpc-0bbbbbbbbbbbbbbb0"
  target_type = "instance"
  health_check {
    path = "/healthz"
  }
}

resource "aws_autoscaling_group" "standby" {
  provider            = aws.standby
  name                = "lab-app-standby"
  min_size            = local.standby.min
  desired_capacity    = local.standby.desired
  max_size            = local.standby.max
  vpc_zone_identifier = local.subnets.standby
  target_group_arns   = [aws_lb_target_group.standby.arn]
  health_check_type   = "ELB"
  launch_template {
    id      = aws_launch_template.standby.id
    version = "$Latest"
  }
}

resource "aws_lb" "standby" {
  provider           = aws.standby
  name               = "lab-app-standby"
  load_balancer_type = "application"
  subnets            = local.subnets.standby
}

# ---- data: a DynamoDB global table in both Regions ----
resource "aws_dynamodb_table" "orders" {
  name             = "lab-orders"
  billing_mode     = "PAY_PER_REQUEST"
  hash_key         = "id"
  stream_enabled   = true
  stream_view_type = "NEW_AND_OLD_IMAGES"
  attribute {
    name = "id"
    type = "S"
  }
  point_in_time_recovery {
    enabled = true
  }
  replica {
    region_name = "eu-central-1"
  }
}

# ---- DNS: failover between the Regions ----
resource "aws_route53_zone" "main" {
  name = "lab-example.com"
}

resource "aws_route53_health_check" "primary" {
  fqdn              = "primary.lab-example.com"
  type              = "HTTPS"
  resource_path     = "/healthz"
  request_interval  = 10
  failure_threshold = 3
}

resource "aws_route53_record" "app" {
  for_each        = { PRIMARY = aws_lb.primary, SECONDARY = aws_lb.standby }
  zone_id         = aws_route53_zone.main.zone_id
  name            = "app.lab-example.com"
  type            = "A"
  set_identifier  = lower(each.key)
  health_check_id = each.key == "PRIMARY" ? aws_route53_health_check.primary.id : null
  failover_routing_policy {
    type = each.key
  }
  alias {
    name                   = each.value.dns_name
    zone_id                = each.value.zone_id
    evaluate_target_health = true
  }
}
