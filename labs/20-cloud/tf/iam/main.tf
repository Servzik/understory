# D3 lab, section 1: IAM planned with the AWS provider and no AWS account (DECISIONS.md D-016). The policy documents
# come from aws_iam_policy_document, which renders JSON locally, so plan shows the exact policies that would be
# created; nothing is ever applied. The lab's evaluator (d3.py) then reads them from `terraform show -json`.
#   a CI role for GitHub Actions (OIDC), its trust condition on the token's subject set by var.gh_sub (StringLike),
#     or no subject condition at all with var.gh_no_sub = true (which IAM itself refuses at create time)
#   a permissions boundary on that role, and its permissions policy
#   a role for a third party (another account) that requires an external ID
#   a service control policy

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

variable "gh_sub" {
  type    = string
  default = "repo:octo-org/octo-repo:ref:refs/heads/main"
}

variable "gh_no_sub" {
  type    = bool
  default = false
}

locals {
  account    = "111122223333" # this lab's (fictional) account
  vendor     = "444455556666" # the third party's account
  gh_issuer  = "token.actions.githubusercontent.com"
  gh_oidc    = "arn:aws:iam::${local.account}:oidc-provider/${local.gh_issuer}"
  artifacts  = "arn:aws:s3:::lab-artifacts"
  boundaryid = "arn:aws:iam::${local.account}:policy/ci-boundary"
}

resource "aws_iam_openid_connect_provider" "gh" {
  url            = "https://${local.gh_issuer}"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_policy_document" "gh_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.gh_oidc]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.gh_issuer}:aud"
      values   = ["sts.amazonaws.com"]
    }
    dynamic "condition" {
      for_each = var.gh_no_sub ? [] : [1]
      content {
        test     = "StringLike"
        variable = "${local.gh_issuer}:sub"
        values   = [var.gh_sub]
      }
    }
  }
}

# the maximum the CI role may ever do, whatever its permissions policy says
data "aws_iam_policy_document" "boundary" {
  statement {
    effect    = "Allow"
    actions   = ["s3:*", "cloudwatch:*", "ec2:*"]
    resources = ["*"]
  }
}

# what the CI role is granted: write build artifacts; it also asks for iam:CreateUser, which the boundary caps
data "aws_iam_policy_document" "ci" {
  statement {
    effect    = "Allow"
    actions   = ["s3:PutObject", "s3:GetObject"]
    resources = ["${local.artifacts}/*"]
  }
  statement {
    effect    = "Allow"
    actions   = ["iam:CreateUser"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "boundary" {
  name   = "ci-boundary"
  policy = data.aws_iam_policy_document.boundary.json
}

resource "aws_iam_role" "ci" {
  name                 = "ci-deploy"
  assume_role_policy   = data.aws_iam_policy_document.gh_trust.json
  max_session_duration = 3600
  permissions_boundary = local.boundaryid
}

resource "aws_iam_role_policy" "ci" {
  name   = "ci-artifacts"
  role   = aws_iam_role.ci.id
  policy = data.aws_iam_policy_document.ci.json
}

# a role a third party assumes from its own account; the external ID is the one it issued to this customer
data "aws_iam_policy_document" "vendor_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${local.vendor}:root"]
    }
    condition {
      test     = "StringEquals"
      variable = "sts:ExternalId"
      values   = ["12345"]
    }
  }
}

resource "aws_iam_role" "vendor" {
  name               = "vendor-cost-reader"
  assume_role_policy = data.aws_iam_policy_document.vendor_trust.json
}

# an SCP: member accounts cannot create long-lived access keys, whatever their IAM policies allow
data "aws_iam_policy_document" "scp" {
  statement {
    effect    = "Deny"
    actions   = ["iam:CreateAccessKey"]
    resources = ["*"]
  }
}

resource "aws_organizations_policy" "no_keys" {
  name    = "deny-access-keys"
  type    = "SERVICE_CONTROL_POLICY"
  content = data.aws_iam_policy_document.scp.json
}
