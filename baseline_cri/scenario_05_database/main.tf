# scenario_05_database/main.tf
# CRI Baseline 2 — Scenario 5: Database Infrastructure
# Resources: RDS PostgreSQL Multi-AZ instance with CMK encryption, automated
#            backups (7-day retention), IAM DB authentication, Secrets Manager
#            password rotation (30-day), CloudWatch logs, Performance Insights,
#            deletion protection, and a least-privilege security group.
# IAM: auditor persona (RDS describe-only).
# Source: terraform-aws-modules/rds/aws v7.2.0 (examples/complete-postgres/main.tf)
#         terraform-aws-modules/security-group/aws v5.3.1

terraform {
  required_version = ">= 1.11.1"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.42"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

variable "aws_region" {
  type    = string
  default = "eu-west-1"
}

variable "vpc_id" {
  description = "VPC ID (from Scenario 02)"
  type        = string
}

variable "database_subnet_group_name" {
  description = "RDS subnet group name (from Scenario 02 VPC module)"
  type        = string
}

variable "app_security_group_id" {
  description = "App-tier security group ID allowed to reach the database (from Scenario 01)"
  type        = string
}

data "aws_caller_identity" "current" {}

locals {
  name = "aws-three-tier-cri"

  tags = {
    Project  = local.name
    Scenario = "05-database"
    Baseline = "CRI"
  }
}

# ── KMS ──────────────────────────────────────────────────────────────────────

resource "aws_kms_key" "data" {
  description         = "KMS key for RDS encryption at rest"
  enable_key_rotation = true

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowAccountRoot"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      }
    ]
  })

  tags = local.tags
}

resource "aws_kms_alias" "data" {
  name          = "alias/${local.name}-data"
  target_key_id = aws_kms_key.data.key_id
}

# ── Database security group ───────────────────────────────────────────────────
# Source: terraform-aws-modules/security-group/aws v5.3.1 (examples/complete/main.tf)
# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
module "db_sg" {
  source  = "terraform-aws-modules/security-group/aws"
  version = "5.3.1"

  name        = "${local.name}-db"
  description = "Database tier security group — allows PostgreSQL from app tier only"
  vpc_id      = var.vpc_id

  computed_ingress_with_source_security_group_id = [
    {
      rule                     = "postgresql-tcp"
      source_security_group_id = var.app_security_group_id
    }
  ]
  number_of_computed_ingress_with_source_security_group_id = 1

  egress_rules       = []
  egress_cidr_blocks = []

  tags = local.tags
}

# ── RDS PostgreSQL (Multi-AZ, hardened) ──────────────────────────────────────
# Source: terraform-aws-modules/rds/aws v7.2.0 (examples/complete-postgres/main.tf)
# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
module "db" {
  source  = "terraform-aws-modules/rds/aws"
  version = "7.2.0"

  identifier = "${local.name}-db"

  engine                   = "postgres"
  engine_version           = "17"
  engine_lifecycle_support = "open-source-rds-extended-support-disabled"
  family                   = "postgres17"
  major_engine_version     = "17"
  instance_class           = "db.t4g.large"

  allocated_storage     = 20
  max_allocated_storage = 100

  db_name  = "cridb"
  username = "cri_admin"
  port     = 5432

  # Secrets Manager manages and rotates the master password automatically.
  manage_master_user_password                       = true
  manage_master_user_password_rotation              = true
  master_user_password_rotation_schedule_expression = "rate(30 days)"

  iam_database_authentication_enabled = true
  kms_key_id                          = aws_kms_key.data.arn

  multi_az               = true
  db_subnet_group_name   = var.database_subnet_group_name
  vpc_security_group_ids = [module.db_sg.security_group_id]

  maintenance_window               = "Mon:00:00-Mon:03:00"
  backup_window                    = "03:00-06:00"
  backup_retention_period          = 7
  skip_final_snapshot              = false
  final_snapshot_identifier_prefix = "${local.name}-final"
  deletion_protection              = true

  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]
  create_cloudwatch_log_group     = true

  performance_insights_enabled          = true
  performance_insights_retention_period = 7

  tags = local.tags
}

# ── IAM: Auditor (RDS describe-only) ──────────────────────────────────────────

data "aws_iam_policy_document" "auditor_rds_policy" {
  statement {
    effect = "Allow"
    actions = [
      "rds:DescribeDBInstances",
      "rds:ListTagsForResource"
    ]
    resources = [module.db.db_instance_arn]
  }
}

resource "aws_iam_policy" "auditor_rds_policy" {
  name   = "${local.name}-auditor-rds"
  policy = data.aws_iam_policy_document.auditor_rds_policy.json
}
