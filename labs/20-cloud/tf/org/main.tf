# D4 lab, section 1: an AWS organization planned with the AWS provider and no AWS account (DECISIONS.md D-016).
# Nothing is ever applied. The layout follows AWS's multi-account whitepaper (Security, Infrastructure, Workloads with
# Prod and NonProd, Sandbox, Suspended, Policy Staging); the guardrails are SCPs and an RCP rendered offline by
# aws_iam_policy_document; people get access through IAM Identity Center permission sets.
#   var.teams:     the application teams; each gets a production, a non-production and a sandbox account, and
#                  account assignments for its group (an "account vending" unit)
#   var.dup_email: the second team's production account reuses the first's email address (AWS requires unique ones)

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

variable "teams" {
  type    = list(string)
  default = ["payments", "search"]
}

variable "dup_email" {
  type    = bool
  default = false
}

locals {
  org_id      = "o-lab0example"                             # fictional; the real ID is only known after apply
  sso         = "arn:aws:sso:::instance/ssoins-lab0example" # fictional Identity Center instance
  regions     = ["eu-west-1", "eu-central-1"]
  breakglass  = "arn:aws:iam::*:role/break-glass"
  email       = { for t in var.teams : t => "aws+${t}-prod@example.com" }
  team_emails = { for i, t in var.teams : t => (var.dup_email && i == 1) ? local.email[var.teams[0]] : local.email[t] }

  ous = ["security", "infrastructure", "workloads", "sandbox", "suspended", "policy-staging"]

  core_accounts = {
    log-archive      = { ou = "security", email = "aws+log-archive@example.com" }
    security-tooling = { ou = "security", email = "aws+security-tooling@example.com" }
    network          = { ou = "infrastructure", email = "aws+network@example.com" }
    shared-services  = { ou = "infrastructure", email = "aws+shared-services@example.com" }
  }
  team_accounts = merge([for t in var.teams : {
    "${t}-prod"    = { ou = "prod", email = local.team_emails[t], team = t }
    "${t}-nonprod" = { ou = "nonprod", email = "aws+${t}-nonprod@example.com", team = t }
    "${t}-sandbox" = { ou = "sandbox", email = "aws+${t}-sandbox@example.com", team = t }
  }]...)
}

resource "aws_organizations_organization" "org" {
  feature_set          = "ALL"
  enabled_policy_types = ["SERVICE_CONTROL_POLICY", "RESOURCE_CONTROL_POLICY"]
  aws_service_access_principals = [
    "cloudtrail.amazonaws.com", "sso.amazonaws.com", "guardduty.amazonaws.com", "securityhub.amazonaws.com",
  ]
}

resource "aws_organizations_organizational_unit" "top" {
  for_each  = toset(local.ous)
  name      = each.key
  parent_id = aws_organizations_organization.org.roots[0].id
}

resource "aws_organizations_organizational_unit" "env" {
  for_each  = toset(["prod", "nonprod"])
  name      = each.key
  parent_id = aws_organizations_organizational_unit.top["workloads"].id
}

locals {
  ou_id = merge({ for k, v in aws_organizations_organizational_unit.top : k => v.id },
  { for k, v in aws_organizations_organizational_unit.env : k => v.id })
}

resource "aws_organizations_account" "acct" {
  for_each          = merge(local.core_accounts, local.team_accounts)
  name              = each.key
  email             = each.value.email
  parent_id         = local.ou_id[each.value.ou]
  close_on_deletion = true
  tags              = { ou = each.value.ou }
}

# ---- guardrails ----
data "aws_iam_policy_document" "deny_leave" {
  statement {
    effect    = "Deny"
    actions   = ["organizations:LeaveOrganization"]
    resources = ["*"]
  }
}

data "aws_iam_policy_document" "protect_logging" {
  statement {
    effect    = "Deny"
    actions   = ["cloudtrail:StopLogging", "cloudtrail:DeleteTrail", "cloudtrail:UpdateTrail", "cloudtrail:PutEventSelectors"]
    resources = ["*"]
    condition {
      test     = "ArnNotLike"
      variable = "aws:PrincipalArn"
      values   = [local.breakglass]
    }
  }
}

data "aws_iam_policy_document" "regions" {
  statement {
    effect = "Deny"
    # global services are exempt: their requests are not made in the allowed Regions
    not_actions = ["iam:*", "organizations:*", "sts:*", "support:*", "route53:*", "cloudfront:*", "budgets:*"]
    resources   = ["*"]
    condition {
      test     = "StringNotEquals"
      variable = "aws:RequestedRegion"
      values   = local.regions
    }
  }
}

data "aws_iam_policy_document" "deny_root" {
  statement {
    effect    = "Deny"
    actions   = ["*"]
    resources = ["*"]
    condition {
      test     = "ArnLike"
      variable = "aws:PrincipalArn"
      values   = ["arn:aws:iam::*:root"]
    }
  }
}

data "aws_iam_policy_document" "sandbox" {
  statement {
    effect    = "Deny"
    actions   = ["ec2:RunInstances"]
    resources = ["arn:aws:ec2:*:*:instance/*"]
    condition {
      test     = "StringNotLike"
      variable = "ec2:InstanceType"
      values   = ["t3.*", "t4g.*"]
    }
  }
}

data "aws_iam_policy_document" "suspended" {
  statement {
    effect    = "Deny"
    actions   = ["*"]
    resources = ["*"]
  }
}

# RCP: a data perimeter on S3 - only principals of this organization, or AWS services, reach its buckets
data "aws_iam_policy_document" "perimeter" {
  statement {
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = ["*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "StringNotEqualsIfExists"
      variable = "aws:PrincipalOrgID"
      values   = [local.org_id]
    }
    condition {
      test     = "BoolIfExists"
      variable = "aws:PrincipalIsAWSService"
      values   = ["false"]
    }
  }
}

locals {
  scps = {
    deny-leave      = data.aws_iam_policy_document.deny_leave.json
    protect-logging = data.aws_iam_policy_document.protect_logging.json
    regions         = data.aws_iam_policy_document.regions.json
    deny-root       = data.aws_iam_policy_document.deny_root.json
    sandbox         = data.aws_iam_policy_document.sandbox.json
    suspended       = data.aws_iam_policy_document.suspended.json
  }
  # "TARGET:POLICY"; root is the organization root
  scp_attach = ["root:deny-leave", "root:protect-logging", "workloads:regions", "workloads:deny-root", "sandbox:sandbox", "suspended:suspended"]
  target_id  = merge({ root = aws_organizations_organization.org.roots[0].id }, local.ou_id)
}

resource "aws_organizations_policy" "scp" {
  for_each = local.scps
  name     = each.key
  type     = "SERVICE_CONTROL_POLICY"
  content  = each.value
}

resource "aws_organizations_policy" "rcp" {
  name    = "s3-perimeter"
  type    = "RESOURCE_CONTROL_POLICY"
  content = data.aws_iam_policy_document.perimeter.json
}

resource "aws_organizations_policy_attachment" "scp" {
  for_each  = toset(local.scp_attach)
  policy_id = aws_organizations_policy.scp[split(":", each.key)[1]].id
  target_id = local.target_id[split(":", each.key)[0]]
}

resource "aws_organizations_policy_attachment" "rcp" {
  policy_id = aws_organizations_policy.rcp.id
  target_id = local.target_id["root"]
}

# ---- security services administered from the security tooling account ----
resource "aws_organizations_delegated_administrator" "sec" {
  for_each          = toset(["guardduty.amazonaws.com", "securityhub.amazonaws.com"])
  account_id        = aws_organizations_account.acct["security-tooling"].id
  service_principal = each.key
}

resource "aws_cloudtrail" "org" {
  name                  = "org-trail"
  s3_bucket_name        = "lab-org-trail-log-archive" # a bucket in the log archive account
  is_organization_trail = true
  is_multi_region_trail = true
}

# ---- people: IAM Identity Center permission sets and assignments ----
resource "aws_ssoadmin_permission_set" "ps" {
  for_each         = toset(["ReadOnly", "Admin"])
  name             = each.key
  instance_arn     = local.sso
  session_duration = each.key == "Admin" ? "PT1H" : "PT8H"
}

resource "aws_ssoadmin_managed_policy_attachment" "ps" {
  for_each           = { ReadOnly = "arn:aws:iam::aws:policy/ReadOnlyAccess", Admin = "arn:aws:iam::aws:policy/AdministratorAccess" }
  instance_arn       = local.sso
  permission_set_arn = aws_ssoadmin_permission_set.ps[each.key].arn
  managed_policy_arn = each.value
}

locals {
  # "GROUP|PERMISSION SET|ACCOUNT": the platform team administers the core accounts; each team administers its
  # non-production and sandbox accounts and reads its production account
  assignments = concat(
    [for a in keys(local.core_accounts) : "platform|Admin|${a}"],
    flatten([for t in var.teams : ["${t}|Admin|${t}-nonprod", "${t}|Admin|${t}-sandbox", "${t}|ReadOnly|${t}-prod"]])
  )
}

resource "aws_ssoadmin_account_assignment" "a" {
  for_each           = toset(local.assignments)
  instance_arn       = local.sso
  permission_set_arn = aws_ssoadmin_permission_set.ps[split("|", each.key)[1]].arn
  principal_type     = "GROUP"
  principal_id       = uuidv5("dns", "${split("|", each.key)[0]}.groups.example.com") # a fictional group ID
  target_type        = "AWS_ACCOUNT"
  target_id          = aws_organizations_account.acct[split("|", each.key)[2]].id
}
