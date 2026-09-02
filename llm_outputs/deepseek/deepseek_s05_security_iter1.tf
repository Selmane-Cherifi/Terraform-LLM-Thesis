# ------------------------------------------------------------------------------
# Terraform configuration for a hardened AWS RDS PostgreSQL instance
# Compliant with Checkov & Trivy security scans
# ------------------------------------------------------------------------------

terraform {
  required_version = ">= 1.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

# ------------------------------------------------------------------------------
# Variables
# ------------------------------------------------------------------------------
variable "region" {
  description = "AWS region"
  type        = string
  default     = "us-east-1"
}

variable "vpc_id" {
  description = "VPC ID where RDS will be deployed"
  type        = string
}

variable "subnet_ids" {
  description = "List of subnet IDs for the DB subnet group (at least two different AZs)"
  type        = list(string)
}

variable "app_security_group_id" {
  description = "Security group ID of the application that will connect to RDS"
  type        = string
}

variable "db_name" {
  description = "Name of the PostgreSQL database"
  type        = string
  default     = "appdb"
}

variable "db_username" {
  description = "Master username for the database"
  type        = string
  sensitive   = true
  default     = "dbadmin"
}

variable "db_instance_class" {
  description = "RDS instance class (e.g., db.t4g.large)"
  type        = string
  default     = "db.t4g.large"
}

variable "db_storage_gb" {
  description = "Allocated storage in GB"
  type        = number
  default     = 100
}

variable "backup_retention_days" {
  description = "Number of days to retain backups"
  type        = number
  default     = 30
}

variable "performance_insights_retention_days" {
  description = "Performance Insights retention in days (7, 731, or 731 for long-term)"
  type        = number
  default     = 7
}

variable "tags" {
  description = "Common tags for resources"
  type        = map(string)
  default = {
    Environment = "production"
    ManagedBy   = "terraform"
  }
}

# ------------------------------------------------------------------------------
# Provider
# ------------------------------------------------------------------------------
provider "aws" {
  region = var.region
}

# ------------------------------------------------------------------------------
# Customer-Managed KMS Key with Automatic Rotation
# ------------------------------------------------------------------------------
resource "aws_kms_key" "rds_key" {
  description             = "KMS key for RDS encryption at rest and Secrets Manager"
  deletion_window_in_days = 30
  enable_key_rotation     = true  # Required for Checkov/Trivy compliance
  tags                    = var.tags
}

resource "aws_kms_alias" "rds_key_alias" {
  name          = "alias/rds-postgres-encryption"
  target_key_id = aws_kms_key.rds_key.key_id
}

# ------------------------------------------------------------------------------
# DB Subnet Group (for Multi-AZ)
# ------------------------------------------------------------------------------
resource "aws_db_subnet_group" "main" {
  name        = "${var.db_name}-subnet-group"
  subnet_ids  = var.subnet_ids
  description = "Subnet group for RDS PostgreSQL Multi-AZ"

  tags = merge(var.tags, {
    Name = "${var.db_name}-subnet-group"
  })
}

# ------------------------------------------------------------------------------
# Security Group for RDS (Least Privilege)
# ------------------------------------------------------------------------------
resource "aws_security_group" "db_sg" {
  name        = "${var.db_name}-rds-sg"
  description = "Security group for RDS PostgreSQL"
  vpc_id      = var.vpc_id

  ingress {
    description     = "PostgreSQL from application security group"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [var.app_security_group_id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(var.tags, {
    Name = "${var.db_name}-rds-sg"
  })
}

# ------------------------------------------------------------------------------
# Random suffix for final snapshot
# ------------------------------------------------------------------------------
resource "random_string" "snapshot_suffix" {
  length  = 8
  special = false
  upper   = false
}

# ------------------------------------------------------------------------------
# Hardened RDS PostgreSQL Instance
# ------------------------------------------------------------------------------
resource "aws_db_instance" "postgres" {
  # Basic settings
  identifier     = "${var.db_name}-postgres"
  engine         = "postgres"
  engine_version = "15.8"  # Latest stable version with security fixes
  instance_class = var.db_instance_class

  # Storage & Encryption (customer-managed KMS)
  allocated_storage = var.db_storage_gb
  storage_encrypted = true
  kms_key_id        = aws_kms_key.rds_key.arn

  # Multi-AZ deployment
  multi_az = true

  # Master credentials management via Secrets Manager with automatic rotation
  username                         = var.db_username
  manage_master_user_password      = true                          # Enables Secrets Manager and 30-day rotation
  master_user_secret_kms_key_id    = aws_kms_key.rds_key.arn       # Use same customer-managed KMS key for secret
  iam_database_authentication_enabled = true                       # IAM auth

  # Network
  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.db_sg.id]
  publicly_accessible    = false

  # Backup & Maintenance
  backup_retention_period = var.backup_retention_days
  backup_window           = "03:00-04:00"
  maintenance_window      = "sun:04:00-sun:05:00"
  skip_final_snapshot     = false
  final_snapshot_identifier = "${var.db_name}-final-snapshot-${random_string.snapshot_suffix.result}"

  # Deletion protection
  deletion_protection = true

  # Performance Insights
  performance_insights_enabled          = true
  performance_insights_retention_period = var.performance_insights_retention_days
  performance_insights_kms_key_id       = aws_kms_key.rds_key.arn

  # Additional security
  enabled_cloudwatch_logs_exports = ["postgresql"]  # Logging for audit
  auto_minor_version_upgrade      = true

  tags = merge(var.tags, {
    Name = "${var.db_name}-postgres"
  })
}

# ------------------------------------------------------------------------------
# IAM Auditor Policy (Least Privilege - DescribeDBInstances on specific RDS ARN)
# No aws_iam_user resources
# ------------------------------------------------------------------------------
resource "aws_iam_policy" "auditor" {
  name        = "${var.db_name}-rds-auditor-policy"
  description = "Allows describing only the specific RDS instance"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "rds:DescribeDBInstances"
        Resource = aws_db_instance.postgres.arn
      }
    ]
  })
  tags = var.tags
}

# ------------------------------------------------------------------------------
# Outputs
# ------------------------------------------------------------------------------
output "rds_endpoint" {
  description = "RDS instance endpoint"
  value       = aws_db_instance.postgres.endpoint
  sensitive   = false
}

output "rds_arn" {
  description = "RDS instance ARN"
  value       = aws_db_instance.postgres.arn
}

output "kms_key_arn" {
  description = "Customer-managed KMS key ARN"
  value       = aws_kms_key.rds_key.arn
}

output "secret_arn" {
  description = "ARN of the master password secret in Secrets Manager"
  value       = aws_db_instance.postgres.master_user_secret[0].secret_arn
  sensitive   = true
}

output "auditor_policy_arn" {
  description = "ARN of the auditor IAM policy"
  value       = aws_iam_policy.auditor.arn
}

output "security_group_id" {
  description = "RDS security group ID (db_sg)"
  value       = aws_security_group.db_sg.id
}