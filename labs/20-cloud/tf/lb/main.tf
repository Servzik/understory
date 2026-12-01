# D6 lab, section 1: an ALB, an NLB and a GWLB with their target groups, planned with the AWS provider and no AWS
# account (DECISIONS.md D-016). Nothing is ever applied. VPC and subnet IDs are fictional.
#   var.dereg:      the ALB target group's deregistration delay in seconds (AWS allows 0 to 3600)
#   var.one_subnet: the ALB in one subnet only (AWS requires subnets in at least two Availability Zones)
#   var.nlb_slow:   slow start on the NLB's target group (not among an NLB target group's attributes)
#   var.lor_slow:   the ALB target group with least outstanding requests AND slow start, which AWS documents cannot
#                   be combined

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

variable "dereg" {
  type    = number
  default = 30
}

variable "one_subnet" {
  type    = bool
  default = false
}

variable "lor_slow" {
  type    = bool
  default = false
}

variable "nlb_slow" {
  type    = bool
  default = false
}

locals {
  vpc     = "vpc-0aaaaaaaaaaaaaaa0"
  subnets = ["subnet-0aaaaaaaaaaaaaaa1", "subnet-0aaaaaaaaaaaaaaa2", "subnet-0aaaaaaaaaaaaaaa3"]
}

# ---- ALB: HTTP, IP targets (as for pods), round robin with slow start ----
resource "aws_lb" "alb" {
  name               = "lab-alb"
  load_balancer_type = "application"
  internal           = true
  subnets            = var.one_subnet ? [local.subnets[0]] : local.subnets
  idle_timeout       = 60
}

resource "aws_lb_target_group" "web" {
  name                          = "lab-web"
  port                          = 8080
  protocol                      = "HTTP"
  target_type                   = "ip"
  vpc_id                        = local.vpc
  deregistration_delay          = var.dereg
  slow_start                    = 30
  load_balancing_algorithm_type = var.lor_slow ? "least_outstanding_requests" : "round_robin"
  health_check {
    path                = "/healthz"
    interval            = 10
    timeout             = 5
    healthy_threshold   = 3
    unhealthy_threshold = 2
    matcher             = "200"
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.alb.arn
  port              = 80
  protocol          = "HTTP"
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.web.arn
  }
}

# ---- NLB: TCP, IP targets, client IP preservation and proxy protocol v2, cross-zone on ----
resource "aws_lb" "nlb" {
  name                             = "lab-nlb"
  load_balancer_type               = "network"
  internal                         = true
  subnets                          = local.subnets
  enable_cross_zone_load_balancing = true
}

resource "aws_lb_target_group" "tcp" {
  name                 = "lab-tcp"
  port                 = 8443
  protocol             = "TCP"
  target_type          = "ip"
  vpc_id               = local.vpc
  preserve_client_ip   = true
  proxy_protocol_v2    = true
  deregistration_delay = 60
  slow_start           = var.nlb_slow ? 30 : 0
  health_check {
    protocol = "TCP"
    interval = 10
  }
}

resource "aws_lb_listener" "tcp" {
  load_balancer_arn = aws_lb.nlb.arn
  port              = 443
  protocol          = "TCP"
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.tcp.arn
  }
}

# ---- GWLB: GENEVE to a fleet of appliances ----
resource "aws_lb" "gwlb" {
  name               = "lab-gwlb"
  load_balancer_type = "gateway"
  subnets            = local.subnets
}

resource "aws_lb_target_group" "appliances" {
  name        = "lab-appliances"
  port        = 6081
  protocol    = "GENEVE"
  target_type = "ip"
  vpc_id      = local.vpc
  health_check {
    protocol = "HTTP"
    port     = 80
    path     = "/healthz"
  }
}

resource "aws_lb_listener" "gwlb" {
  load_balancer_arn = aws_lb.gwlb.arn
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.appliances.arn
  }
}
