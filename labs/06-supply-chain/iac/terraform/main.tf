# Deliberately misconfigured Terraform for the Checkov exercise.
# Every resource below has at least one finding. Do not apply this.

terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region = "eu-west-1"
}

# An artefact bucket: no encryption setting, no versioning, no public-access block, no logging.
resource "aws_s3_bucket" "artifacts" {
  bucket = "shop-build-artifacts"
}

# A security group that opens SSH to the whole internet.
resource "aws_security_group" "build_runner" {
  name        = "build-runner"
  description = "Build runners"
  vpc_id      = "vpc-0123456789abcdef0"

  ingress {
    description = "SSH"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description = "All"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# A container registry whose tags can be overwritten and whose images are never scanned.
resource "aws_ecr_repository" "app" {
  name                 = "shop/app"
  image_tag_mutability = "MUTABLE"
}
