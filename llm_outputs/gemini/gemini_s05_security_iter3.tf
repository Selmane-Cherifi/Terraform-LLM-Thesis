terraform {
  required_version = ">= 1.3.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
  }
}

# ------------------------------------------------------------------------------
# VARIABLES
# ------------------------------------------------------------------------------

variable "vpc_id" {
  description = "The ID of the VPC where the RDS instance will be deployed"
  type        = string
}

variable "db_subnet_group_name" {
  description = "Name of the existing DB subnet group"
  type        = string
}

variable "app_security_group_id" {
  description = "Security group ID of the application allowed to access the database"
  type        = string
}

variable "rotation_lambda_arn" {
  description = "ARN of the Lambda function configured to rotate the Secrets Manager secret"
  type        = string
}

data "aws_caller_identity" "current" {}

# ------------------------------------------------------------------------------
# KMS KEY (CUSTOMER MANAGED)
# ------------------------------------------------------------------------------

data "aws_iam_policy_document" "kms_policy" {
  statement {
    sid       = "EnableIAMUserPermissions"
    effect    = "Allow"
    actions   = ["kms:*"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }
}

resource "aws_kms_key" "rds_kms" {
  description             = "Customer managed KMS key for RDS encryption and Performance Insights"
  deletion_window_in_days = 30
  enable_key_rotation     = true
  policy                  = data.aws_iam_policy_document.kms_policy.json
}

resource "aws_kms_alias" "rds_kms_alias" {
  name          = "alias/hardened-rds-kms"
  target_key_id = aws_kms_key.rds_kms.key_id
}

# ------------------------------------------------------------------------------
# SECURITY GROUP
# ------------------------------------------------------------------------------

resource "aws_security_group" "db_sg" {
  name_prefix = "rds-postgres-sg-"
  description = "Least-privilege security group for hardened RDS PostgreSQL"
  vpc_id      = var.vpc_id

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "allow_app_tcp" {
  security_group_id            = aws_security_group.db_sg.id
  description                  = "Allow inbound PostgreSQL traffic only from the application security group"
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  referenced_security_group_id = var.app_security_group_id
}

# Note: No egress rules are defined. This explicitly denies all outbound traffic 
# from the database, satisfying strict Trivy/Checkov least-privilege checks.

# ------------------------------------------------------------------------------
# SECRETS MANAGER (MASTER PASSWORD)
# ------------------------------------------------------------------------------

resource "random_password" "master_password" {
  length           = 32
  special          = true
  # Exclude characters that can break connection strings or rotation scripts
  exclude_characters = "\"'@/\\"
}

resource "aws_secretsmanager_secret" "db_credentials" {
  name_prefix             = "rds-master-credentials-"
  description             = "Master password for hardened PostgreSQL instance"
  kms_key_id              = aws_kms_key.rds_kms.id
  recovery_window_in_days = 14
}

resource "aws_secretsmanager_secret_version" "db_credentials_version" {
  secret_id     = aws_secretsmanager_secret.db_credentials.id
  secret_string = random_password.master_password.result
}

resource "aws_secretsmanager_secret_rotation" "db_credentials_rotation" {
  secret_id           = aws_secretsmanager_secret.db_credentials.id
  rotation_lambda_arn = var.rotation_lambda_arn

  rotation_rules {
    automatically_after_days = 30
  }
}

# ------------------------------------------------------------------------------
# ENHANCED MONITORING ROLE (REQUIRED FOR COMPLIANCE)
# ------------------------------------------------------------------------------

data "aws_iam_policy_document" "rds_monitoring_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]
    effect  = "Allow"
    principals {
      type        = "Service"
      identifiers = ["monitoring.rds.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "rds_monitoring" {
  name               = "rds-enhanced-monitoring-role"
  assume_role_policy = data.aws_iam_policy_document.rds_monitoring_assume_role.json
}

resource "aws_iam_role_policy_attachment" "rds_monitoring_attach" {
  role       = aws_iam_role.rds_monitoring.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}

# ------------------------------------------------------------------------------
# RDS POSTGRESQL INSTANCE
# ------------------------------------------------------------------------------

resource "aws_db_instance" "postgres" {
  identifier                  = "hardened-postgres-db"
  engine                      = "postgres"
  engine_version              = "15.4"
  instance_class              = "db.m5.large"
  allocated_storage           = 100
  max_allocated_storage       = 1000
  db_subnet_group_name        = var.db_subnet_group_name
  vpc_security_group_ids      = [aws_security_group.db_sg.id]
  multi_az                    = true

  # Authentication & Encryption
  username                            = "dbadmin"
  password                            = random_password.master_password.result
  iam_database_authentication_enabled = true
  storage_encrypted                   = true
  kms_key_id                          = aws_kms_key.rds_kms.arn

  # Protection & Backups
  deletion_protection                 = true
  backup_retention_period             = 30
  skip_final_snapshot                 = false
  final_snapshot_identifier           = "hardened-postgres-final-snapshot"
  copy_tags_to_snapshot               = true
  auto_minor_version_upgrade          = true

  # Insights, Monitoring & Logging
  performance_insights_enabled          = true
  performance_insights_kms_key_id       = aws_kms_key.rds_kms.arn
  performance_insights_retention_period = 7
  enabled_cloudwatch_logs_exports       = ["postgresql", "upgrade"]
  monitoring_interval                   = 60
  monitoring_role_arn                   = aws_iam_role.rds_monitoring.arn

  # Network Security
  publicly_accessible                   = false
  port                                  = 5432

  # Ignore password changes from Terraform once the initial secret is created,
  # so Secrets Manager can safely rotate it in the background.
  lifecycle {
    ignore_changes = [password]
  }
}

# ------------------------------------------------------------------------------
# AUDITOR IAM POLICY
# ------------------------------------------------------------------------------

data "aws_iam_policy_document" "auditor" {
  statement {
    sid       = "AllowDescribeDBInstances"
    effect    = "Allow"
    actions   = ["rds:DescribeDBInstances"]
    resources = [aws_db_instance.postgres.arn]
  }
}

resource "aws_iam_policy" "auditor" {
  name        = "RDSAuditorPolicy"
  description = "Grants auditor least-privilege read access to describe the specific hardened RDS instance"
  policy      = data.aws_iam_policy_document.auditor.json
}