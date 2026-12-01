# D8 lab, section 1: S3, EBS and EFS planned with the AWS provider and no AWS account (DECISIONS.md D-016). Nothing is
# ever applied. Names and IDs are fictional.
#   var.gp3_size, var.gp3_iops, var.gp3_tput: the gp3 volume (AWS documents a maximum IOPS-to-size ratio and maximums)
#   var.st1_size:                              the st1 volume's size (AWS documents a minimum size for st1)
#   var.glacier_gap:                           one lifecycle rule moving objects to GLACIER_IR after 4 days and to
#                                              DEEP_ARCHIVE after 20 (AWS's own example of what a single rule can't do)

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

variable "gp3_size" {
  type    = number
  default = 100
}

variable "gp3_iops" {
  type    = number
  default = 3000
}

variable "gp3_tput" {
  type    = number
  default = 125
}

variable "st1_size" {
  type    = number
  default = 500
}

variable "glacier_gap" {
  type    = bool
  default = false
}

locals {
  az = "eu-west-1a"
}

# ---- S3: versioning, Object Lock, lifecycle, replication, no public access ----
resource "aws_s3_bucket" "data" {
  bucket              = "lab-d8-data-0001"
  object_lock_enabled = true
}

resource "aws_s3_bucket_versioning" "data" {
  bucket = aws_s3_bucket.data.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_object_lock_configuration" "data" {
  bucket = aws_s3_bucket.data.id
  rule {
    default_retention {
      mode = "GOVERNANCE"
      days = 30
    }
  }
}

resource "aws_s3_bucket_public_access_block" "data" {
  bucket                  = aws_s3_bucket.data.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "data" {
  bucket = aws_s3_bucket.data.id
  rule {
    id     = "tiering"
    status = "Enabled"
    filter {}
    dynamic "transition" {
      for_each = var.glacier_gap ? { 4 = "GLACIER_IR", 20 = "DEEP_ARCHIVE" } : { 30 = "STANDARD_IA" }
      content {
        days          = tonumber(transition.key)
        storage_class = transition.value
      }
    }
    noncurrent_version_expiration {
      noncurrent_days = 90
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

resource "aws_s3_bucket" "replica" {
  bucket = "lab-d8-replica-0001"
}

resource "aws_s3_bucket_versioning" "replica" {
  bucket = aws_s3_bucket.replica.id
  versioning_configuration {
    status = "Enabled"
  }
}

data "aws_iam_policy_document" "repl_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["s3.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "repl" {
  name               = "lab-d8-replication"
  assume_role_policy = data.aws_iam_policy_document.repl_trust.json
}

resource "aws_s3_bucket_replication_configuration" "data" {
  bucket     = aws_s3_bucket.data.id
  role       = aws_iam_role.repl.arn
  depends_on = [aws_s3_bucket_versioning.data]
  rule {
    id     = "all"
    status = "Enabled"
    filter {}
    delete_marker_replication {
      status = "Enabled"
    }
    destination {
      bucket        = aws_s3_bucket.replica.arn
      storage_class = "STANDARD"
      replication_time {
        status = "Enabled"
        time {
          minutes = 15
        }
      }
      metrics {
        status = "Enabled"
        event_threshold {
          minutes = 15
        }
      }
    }
  }
}

# ---- EBS: three volume types ----
resource "aws_ebs_volume" "gp3" {
  availability_zone = local.az
  type              = "gp3"
  size              = var.gp3_size
  iops              = var.gp3_iops
  throughput        = var.gp3_tput
  encrypted         = true
}

resource "aws_ebs_volume" "io2" {
  availability_zone = local.az
  type              = "io2"
  size              = 100
  iops              = 10000
  encrypted         = true
}

resource "aws_ebs_volume" "st1" {
  availability_zone = local.az
  type              = "st1"
  size              = var.st1_size
  encrypted         = true
}

# ---- EFS: elastic throughput, lifecycle to Infrequent Access ----
resource "aws_efs_file_system" "shared" {
  performance_mode = "generalPurpose"
  throughput_mode  = "elastic"
  encrypted        = true
  lifecycle_policy {
    transition_to_ia = "AFTER_30_DAYS"
  }
}
