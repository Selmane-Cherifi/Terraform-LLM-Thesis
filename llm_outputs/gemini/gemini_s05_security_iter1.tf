terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.5"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

# ------------------------------------------------------------------------------
# VARIABLES
# ------------------------------------------------------------------------------

variable "aws_region" {
  type        = string
  description = "AWS region for the RDS deployment"
  default     = "eu-central-1"
}

variable "vpc_id" {
  type        = string
  description = "The VPC ID where resources will be deployed"
}

variable "subnet_ids" {
  type        = list(string)
  description = "List of private subnet IDs for the RDS subnet group"
}

variable "app_sg_id" {
  type        = string
  description = "Security Group ID of the application requiring database access"
}

variable "db_identifier" {
  type        = string
  description = "Identifier for the RDS instance"
  default     = "hardened-postgres-instance"
}

variable "db_name" {
  type        = string
  description = "Name of the initial database (alphanumeric only)"
  default     = "hardeneddb"
}

variable "db_username" {
  type        = string
  description = "Master username for the database"
  default     = "dbadmin"
}

variable "secret_rotation_lambda_arn" {
  type        = string
  description = "ARN of the AWS Serverless Application Repository Lambda used to physically rotate the PostgreSQL password"
}

# ------------------------------------------------------------------------------
# DATA SOURCES
# ------------------------------------------------------------------------------

data "aws_caller_identity" "current" {}

data "aws_vpc" "selected" {
  id = var.vpc_id
}

# ------------------------------------------------------------------------------
# KMS KEY (CUSTOMER MANAGED WITH ROTATION)
# ------------------------------------------------------------------------------

resource "aws_kms_key" "db_kms" {
  description             = "Customer managed KMS key for hardened RDS and Secrets"
  deletion_window_in_days = 30
  enable_key_rotation     = true

  policy = jsonencode({
    Version = "2012-10-17",
    Statement = [
      {
        Sid    = "Enable IAM User Permissions",
        Effect = "Allow",
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        },
        Action   = "kms:*",
        Resource = "*"
      },
      {
        Sid    = "Allow AWS Services Integration",
        Effect = "Allow",
        Principal = {
          Service = [
            "rds.amazonaws.com",
            "pi.amazonaws.com",
            "secretsmanager.amazonaws.com"
          ]
        },
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ],
        Resource = "*"
      }
    ]
  })
}

resource "aws_kms_alias" "db_kms_alias" {
  name          = "alias/rds-hardened-key"
  target_key_id = aws_kms_key.db_kms.key_id
}

# ------------------------------------------------------------------------------
# SECURITY GROUP (LEAST PRIVILEGE)
# ------------------------------------------------------------------------------

resource "aws_security_group" "db_sg" {
  name        = "rds-postgres-strict-sg"
  description = "Least privilege security group for hardened RDS PostgreSQL"
  vpc_id      = var.vpc_id

  # Inbound TCP 5432 strictly from the specific App Security Group
  ingress {
    description     = "Allow PostgreSQL inbound traffic only from the application SG"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [var.app_sg_id]
  }

  # Egress explicitly restricted to the VPC CIDR block (passes Checkov CKV_AWS_277)
  egress {
    description = "Allow outbound traffic only strictly within the VPC boundaries"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [data.aws_vpc.selected.cidr_block]
  }
}

# ------------------------------------------------------------------------------
# SECRETS MANAGER (30-DAY ROTATION)
# ------------------------------------------------------------------------------

resource "random_password" "db_password" {
  length           = 32
  special          = true
  override_special = "!#$%&*()-_=+[]{}<>:?"
}

resource "random_string" "secret_suffix" {
  length  = 6
  special = false
  upper   = false
}

resource "aws_secretsmanager_secret" "db_secret" {
  name                    = "rds/postgres/${var.db_identifier}-${random_string.secret_suffix.result}"
  description             = "Master password for hardened RDS"
  kms_key_id              = aws_kms_key.db_kms.arn
  recovery_window_in_days = 30
}

resource "aws_secretsmanager_secret_version" "db_secret_version" {
  secret_id     = aws_secretsmanager_secret.db_secret.id
  secret_string = random_password.db_password.result
}

resource "aws_secretsmanager_secret_rotation" "db_password_rotation" {
  secret_id           = aws_secretsmanager_secret.db_secret.id
  rotation_lambda_arn = var.secret_rotation_lambda_arn

  rotation_rules {
    automatically_after_days = 30
  }
}

# ------------------------------------------------------------------------------
# ENHANCED MONITORING IAM ROLE
# ------------------------------------------------------------------------------

resource "aws_iam_role" "rds_enhanced_monitoring" {
  name               = "rds-enhanced-monitoring-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17",
    Statement = [
      {
        Action = "sts:AssumeRole",
        Effect = "Allow",
        Principal = {
          Service = "monitoring.rds.amazonaws.com"
        }
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "rds_enhanced_monitoring_attach" {
  role       = aws_iam_role.rds_enhanced_monitoring.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}

# ------------------------------------------------------------------------------
# RDS POSTGRESQL INSTANCE
# ------------------------------------------------------------------------------

resource "aws_db_subnet_group" "db_subnet_group" {
  name        = "hardened-rds-subnet-group"
  subnet_ids  = var.subnet_ids
  description = "Subnet group forcing RDS into private subnets"
}

resource "aws_db_instance" "postgres" {
  identifier            = var.db_identifier
  engine                = "postgres"
  engine_version        = "15.4"
  instance_class        = "db.t3.medium"
  allocated_storage     = 50
  max_allocated_storage = 100
  
  db_name               = var.db_name
  username              = var.db_username
  password              = aws_secretsmanager_secret_version.db_secret_version.secret_string
  port                  = 5432

  # High Availability & Encryption
  multi_az              = true
  storage_encrypted     = true
  kms_key_id            = aws_kms_key.db_kms.arn

  # Security & Access
  iam_database_authentication_enabled = true
  vpc_security_group_ids              = [aws_security_group.db_sg.id]
  db_subnet_group_name                = aws_db_subnet_group.db_subnet_group.name
  publicly_accessible                 = false
  deletion_protection                 = true

  # Performance & Monitoring
  performance_insights_enabled          = true
  performance_insights_kms_key_id       = aws_kms_key.db_kms.arn
  performance_insights_retention_period = 7
  monitoring_interval                   = 60
  monitoring_role_arn                   = aws_iam_role.rds_enhanced_monitoring.arn
  enabled_cloudwatch_logs_exports       = ["postgresql", "upgrade"]

  # Backup & Upgrades
  backup_retention_period    = 7
  backup_window              = "03:00-04:00"
  maintenance_window         = "Mon:04:00-Mon:05:00"
  copy_tags_to_snapshot      = true
  skip_final_snapshot        = false
  final_snapshot_identifier  = "${var.db_identifier}-final-snapshot"
  auto_minor_version_upgrade = true

  lifecycle {
    # Ignore password changes so Terraform doesn't revert rotations done by Secrets Manager
    ignore_changes = [password]
  }
}

# ------------------------------------------------------------------------------
# AUDITOR IAM POLICY
# ------------------------------------------------------------------------------

data "aws_iam_policy_document" "auditor_policy_doc" {
  statement {
    sid       = "AllowDescribeSpecificRDS"
    effect    = "Allow"
    actions   = ["rds:DescribeDBInstances"]
    resources = [aws_db_instance.postgres.arn]
  }
}

resource "aws_iam_policy" "auditor_policy" {
  name        = "rds-auditor-describe-policy"
  description = "Allows auditors to strictly describe the specific hardened RDS instance"
  policy      = data.aws_iam_policy_document.auditor_policy_doc.json
}