# Added only for the plan scans. Fake credentials and skip flags let `terraform plan` run offline:
# creating new resources needs no AWS API calls. Never apply this.
terraform {
  required_providers {
    aws = { source = "hashicorp/aws", version = "6.74.0" }
  }
}
provider "aws" {
  region                      = "eu-west-1"
  access_key                  = "lab-fake"
  secret_key                  = "lab-fake"
  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
}
