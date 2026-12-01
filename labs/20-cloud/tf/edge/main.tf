# D7 lab, section 1: Route 53, CloudFront and WAF planned with the AWS provider and no AWS account (DECISIONS.md D-016).
# Nothing is ever applied. Names, IDs and addresses are fictional (documentation ranges and example domains).
#   var.apex_cname:  a CNAME at the zone apex (DNS forbids it; Route 53 offers alias records instead)
#   var.alias_ttl:   a TTL on an alias record (Route 53 uses the target's TTL for alias records)
#   var.hc_interval: the health check's request interval (Route 53 offers 10 or 30 seconds)
#   var.rate:        the WAF rate-based rule's limit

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

# WAF web ACLs for CloudFront live in us-east-1
provider "aws" {
  alias                       = "use1"
  region                      = "us-east-1"
  access_key                  = "lab-not-a-key"
  secret_key                  = "lab-not-a-secret"
  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
  skip_region_validation      = true
}

variable "apex_cname" {
  type    = bool
  default = false
}

variable "alias_ttl" {
  type    = bool
  default = false
}

variable "hc_interval" {
  type    = number
  default = 10
}

variable "rate" {
  type    = number
  default = 2000
}

locals {
  domain   = "lab-example.com"
  alb_dns  = "lab-alb-123456789.eu-west-1.elb.amazonaws.com" # fictional
  alb_zone = "Z0000000000000LABALB"                          # fictional hosted zone ID of the load balancer
  bucket   = "lab-assets.s3.eu-west-1.amazonaws.com"         # fictional
}

# ---- Route 53 ----
resource "aws_route53_zone" "main" {
  name = local.domain
}

# the apex: an alias to the load balancer (or, with apex_cname, a CNAME, which DNS does not allow there)
resource "aws_route53_record" "apex" {
  zone_id = aws_route53_zone.main.zone_id
  name    = local.domain
  type    = var.apex_cname ? "CNAME" : "A"
  ttl     = var.apex_cname || var.alias_ttl ? 300 : null
  records = var.apex_cname ? [local.alb_dns] : null
  dynamic "alias" {
    for_each = var.apex_cname ? [] : [1]
    content {
      name                   = local.alb_dns
      zone_id                = local.alb_zone
      evaluate_target_health = true
    }
  }
}

resource "aws_route53_health_check" "primary" {
  fqdn              = "primary.${local.domain}"
  type              = "HTTPS"
  resource_path     = "/healthz"
  port              = 443
  request_interval  = var.hc_interval
  failure_threshold = 3
}

resource "aws_route53_record" "failover" {
  for_each        = { primary = "192.0.2.10", secondary = "198.51.100.10" }
  zone_id         = aws_route53_zone.main.zone_id
  name            = "app.${local.domain}"
  type            = "A"
  ttl             = 60
  records         = [each.value]
  set_identifier  = each.key
  health_check_id = each.key == "primary" ? aws_route53_health_check.primary.id : null
  failover_routing_policy {
    type = upper(each.key)
  }
}

resource "aws_route53_record" "weighted" {
  for_each       = { stable = { ip = "192.0.2.20", w = 90 }, canary = { ip = "192.0.2.21", w = 10 } }
  zone_id        = aws_route53_zone.main.zone_id
  name           = "api.${local.domain}"
  type           = "A"
  ttl            = 60
  records        = [each.value.ip]
  set_identifier = each.key
  weighted_routing_policy {
    weight = each.value.w
  }
}

resource "aws_route53_record" "latency" {
  for_each       = { eu-west-1 = "192.0.2.30", us-east-1 = "198.51.100.30" }
  zone_id        = aws_route53_zone.main.zone_id
  name           = "edge.${local.domain}"
  type           = "A"
  ttl            = 60
  records        = [each.value]
  set_identifier = each.key
  latency_routing_policy {
    region = each.key
  }
}

# ---- WAF (for CloudFront: us-east-1, scope CLOUDFRONT) ----
resource "aws_wafv2_web_acl" "edge" {
  provider = aws.use1
  name     = "lab-edge"
  scope    = "CLOUDFRONT"
  default_action {
    allow {}
  }
  rule {
    name     = "common"
    priority = 1
    override_action {
      none {}
    }
    statement {
      managed_rule_group_statement {
        vendor_name = "AWS"
        name        = "AWSManagedRulesCommonRuleSet"
      }
    }
    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "common"
      sampled_requests_enabled   = true
    }
  }
  rule {
    name     = "rate"
    priority = 2
    action {
      block {}
    }
    statement {
      rate_based_statement {
        limit              = var.rate
        aggregate_key_type = "IP"
      }
    }
    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "rate"
      sampled_requests_enabled   = true
    }
  }
  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "lab-edge"
    sampled_requests_enabled   = true
  }
}

# ---- CloudFront: S3 behind origin access control, the ALB behind a secret header, a cache policy ----
resource "aws_cloudfront_origin_access_control" "s3" {
  name                              = "lab-assets"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

resource "aws_cloudfront_cache_policy" "static" {
  name        = "lab-static"
  min_ttl     = 0
  default_ttl = 86400
  max_ttl     = 31536000
  parameters_in_cache_key_and_forwarded_to_origin {
    cookies_config {
      cookie_behavior = "none"
    }
    headers_config {
      header_behavior = "none"
    }
    query_strings_config {
      query_string_behavior = "none"
    }
  }
}

resource "aws_cloudfront_cache_policy" "api" {
  name        = "lab-api"
  min_ttl     = 0
  default_ttl = 0
  max_ttl     = 1
  parameters_in_cache_key_and_forwarded_to_origin {
    cookies_config {
      cookie_behavior = "none"
    }
    headers_config {
      header_behavior = "none"
    }
    query_strings_config {
      query_string_behavior = "all"
    }
  }
}

resource "aws_cloudfront_distribution" "main" {
  enabled    = true
  aliases    = []
  web_acl_id = aws_wafv2_web_acl.edge.arn

  origin {
    origin_id                = "assets"
    domain_name              = local.bucket
    origin_access_control_id = aws_cloudfront_origin_access_control.s3.id
  }
  origin {
    origin_id   = "alb"
    domain_name = local.alb_dns
    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "https-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
    custom_header {
      name  = "X-Origin-Verify"
      value = "lab-not-a-secret" # the ALB's listener rule (or WAF) rejects requests without it
    }
  }

  default_cache_behavior {
    target_origin_id       = "assets"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]
    cache_policy_id        = aws_cloudfront_cache_policy.static.id
  }
  ordered_cache_behavior {
    path_pattern           = "/api/*"
    target_origin_id       = "alb"
    viewer_protocol_policy = "https-only"
    allowed_methods        = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods         = ["GET", "HEAD"]
    cache_policy_id        = aws_cloudfront_cache_policy.api.id
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }
  viewer_certificate {
    cloudfront_default_certificate = true
  }
}
