terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

locals {
  tags = merge(
    {
      ManagedBy = "Terraform"
      Service   = "rds-postgresql"
      Name      = var.db_identifier
    },
    var.tags
  )
}

variable "aws_region" {
  type        = string
  description = "AWS region for all resources."
}

variable "vpc_id" {
  type        = string
  description = "VPC where the database security group and subnet group will live."
}

variable "private_subnet_ids" {
  type        = list(string)
  description = "At least two private subnet IDs in distinct AZs for the RDS subnet group."
}

variable "application_security_group_id" {
  type        = string
  description = "Security group ID of the application tier allowed to reach PostgreSQL on 5432."
}

variable "db_identifier" {
  type        = string
  description = "RDS DB instance identifier."
}

variable "db_name" {
  type        = string
  description = "Initial database name."
  default     = "appdb"
}

variable "master_username" {
  type        = string
  description = "Master username for the database."
  default     = "dbadmin"
}

variable "db_instance_class" {
  type        = string
  description = "RDS instance class."
  default     = "db.m6g.large"
}

variable "allocated_storage_gb" {
  type        = number
  description = "Initial allocated storage in GiB."
  default     = 100
}

variable "max_allocated_storage_gb" {
  type        = number
  description = "Maximum storage for autoscaling in GiB."
  default     = 200
}

variable "tags" {
  type        = map(string)
  description = "Additional tags to apply."
  default     = {}
}

resource "aws_kms_key" "rds" {
  description             = "CMK for RDS PostgreSQL storage, Performance Insights, and master password secret"
  deletion_window_in_days = 30
  enable_key_rotation     = true

  tags = local.tags
}

resource "aws_db_subnet_group" "this" {
  name        = "${var.db_identifier}-subnets"
  description = "Private subnets for hardened RDS PostgreSQL"
  subnet_ids  = var.private_subnet_ids

  tags = local.tags
}

resource "aws_security_group" "db_sg" {
  name_prefix           = "${var.db_identifier}-db-"
  description           = "Least-privilege SG for PostgreSQL"
  vpc_id                = var.vpc_id
  revoke_rules_on_delete = true

  ingress {
    description     = "PostgreSQL from application security group only"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [var.application_security_group_id]
  }

  egress = []

  tags = merge(local.tags, {
    Name = "${var.db_identifier}-db-sg"
  })
}

resource "aws_db_instance" "postgres" {
  identifier = var.db_identifier

  engine         = "postgres"
  instance_class = var.db_instance_class
  db_name        = var.db_name
  username       = var.master_username

  allocated_storage     = var.allocated_storage_gb
  max_allocated_storage = var.max_allocated_storage_gb
  storage_type          = "gp3"

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.db_sg.id]

  multi_az               = true
  publicly_accessible    = false
  storage_encrypted      = true
  kms_key_id             = aws_kms_key.rds.arn
  deletion_protection    = true
  backup_retention_period = 7

  manage_master_user_password   = true
  master_user_secret_kms_key_id = aws_kms_key.rds.arn

  iam_database_authentication_enabled = true

  performance_insights_enabled    = true
  performance_insights_kms_key_id  = aws_kms_key.rds.arn
  performance_insights_retention_period = 7

  auto_minor_version_upgrade = true
  apply_immediately          = false
  copy_tags_to_snapshot      = true
  skip_final_snapshot        = false
  final_snapshot_identifier  = "${var.db_identifier}-final"

  enabled_cloudwatch_logs_exports = ["postgresql"]

  tags = merge(local.tags, {
    Name = var.db_identifier
  })
}

resource "aws_secretsmanager_secret_rotation" "master_password" {
  secret_id = aws_db_instance.postgres.master_user_secret[0].secret_arn

  rotation_rules {
    automatically_after_days = 30
  }

  depends_on = [aws_db_instance.postgres]
}

resource "aws_iam_policy" "auditor_describe_db_instances" {
  name        = "${var.db_identifier}-auditor-describe-dbinstances"
  description = "Read-only auditor access scoped to this specific RDS instance"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "DescribeOnlyThisDBInstance"
        Effect   = "Allow"
        Action   = ["rds:DescribeDBInstances"]
        Resource = aws_db_instance.postgres.arn
      }
    ]
  })

  tags = local.tags
}