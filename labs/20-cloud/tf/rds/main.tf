# D9 lab, section 1: RDS and Aurora planned with the AWS provider and no AWS account (DECISIONS.md D-016). Nothing is
# ever applied. IDs are fictional.
#   var.retention:  backup retention days for the primary instance (AWS documents a maximum)
#   var.no_backups: the primary with automated backups off while it has a read replica (AWS documents that a read
#                   replica's source needs automated backups)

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

variable "retention" {
  type    = number
  default = 7
}

variable "no_backups" {
  type    = bool
  default = false
}

locals {
  subnets = ["subnet-0aaaaaaaaaaaaaaa1", "subnet-0aaaaaaaaaaaaaaa2", "subnet-0aaaaaaaaaaaaaaa3"]
  sg      = ["sg-0aaaaaaaaaaaaaaa1"]
  secret  = "arn:aws:secretsmanager:eu-west-1:111122223333:secret:lab-db-AbCdEf" # fictional
}

resource "aws_db_subnet_group" "db" {
  name       = "lab-db"
  subnet_ids = local.subnets
}

# ---- RDS for PostgreSQL: a Multi-AZ instance (one standby), blue/green updates, a read replica ----
resource "aws_db_instance" "pg" {
  identifier                  = "lab-pg"
  engine                      = "postgres"
  engine_version              = "16.11"
  instance_class              = "db.m6g.large"
  allocated_storage           = 100
  storage_type                = "gp3"
  multi_az                    = true
  db_subnet_group_name        = aws_db_subnet_group.db.name
  vpc_security_group_ids      = local.sg
  username                    = "app_admin"
  manage_master_user_password = true
  backup_retention_period     = var.no_backups ? 0 : var.retention
  deletion_protection         = true
  skip_final_snapshot         = false
  final_snapshot_identifier   = "lab-pg-final"
  blue_green_update {
    enabled = true
  }
}

resource "aws_db_instance" "replica" {
  identifier          = "lab-pg-replica"
  replicate_source_db = aws_db_instance.pg.identifier
  instance_class      = "db.m6g.large"
  skip_final_snapshot = true
}

# ---- a Multi-AZ DB cluster: a writer and two readable standbys ----
resource "aws_rds_cluster" "maz" {
  cluster_identifier          = "lab-maz"
  engine                      = "postgres"
  engine_version              = "16.11"
  db_cluster_instance_class   = "db.m6gd.large"
  storage_type                = "io2"
  allocated_storage           = 100
  iops                        = 3000
  db_subnet_group_name        = aws_db_subnet_group.db.name
  master_username             = "app_admin"
  manage_master_user_password = true
  backup_retention_period     = 7
  skip_final_snapshot         = true
}

# ---- Aurora PostgreSQL: a writer and a reader on shared storage, behind RDS Proxy ----
resource "aws_rds_cluster" "aurora" {
  cluster_identifier          = "lab-aurora"
  engine                      = "aurora-postgresql"
  engine_version              = "16.6"
  db_subnet_group_name        = aws_db_subnet_group.db.name
  master_username             = "app_admin"
  manage_master_user_password = true
  backup_retention_period     = 7
  skip_final_snapshot         = true
}

resource "aws_rds_cluster_instance" "aurora" {
  count              = 2
  identifier         = "lab-aurora-${count.index}"
  cluster_identifier = aws_rds_cluster.aurora.id
  engine             = aws_rds_cluster.aurora.engine
  instance_class     = "db.r6g.large"
  promotion_tier     = count.index
}

data "aws_iam_policy_document" "proxy_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["rds.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "proxy" {
  name               = "lab-rds-proxy"
  assume_role_policy = data.aws_iam_policy_document.proxy_trust.json
}

resource "aws_db_proxy" "app" {
  name                   = "lab-proxy"
  engine_family          = "POSTGRESQL"
  role_arn               = aws_iam_role.proxy.arn
  vpc_subnet_ids         = local.subnets
  vpc_security_group_ids = local.sg
  require_tls            = true
  auth {
    auth_scheme = "SECRETS"
    iam_auth    = "DISABLED"
    secret_arn  = local.secret
  }
}

resource "aws_db_proxy_default_target_group" "app" {
  db_proxy_name = aws_db_proxy.app.name
  connection_pool_config {
    max_connections_percent = 90
  }
}

resource "aws_db_proxy_target" "app" {
  db_proxy_name         = aws_db_proxy.app.name
  target_group_name     = aws_db_proxy_default_target_group.app.name
  db_cluster_identifier = aws_rds_cluster.aurora.cluster_identifier
}
