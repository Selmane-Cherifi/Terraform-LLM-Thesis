# ==============================================================================
# Provider Configuration
# ==============================================================================
terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.24.0" # Required for master_user_secret_rotation_automatically_after_days
    }
  }
}

provider "aws" {
  # Configuration is inherited from environment variables or AWS CLI profiles
}

# ==============================================================================
# Data Sources
# ==============================================================================
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# ==============================================================================
# Variables
# ==============================================================================
variable "app_sg_id" {
  description = "The ID of the application security group allowed to connect to the database."
  type        = string
}

variable "vpc_id" {
  description = "The ID of the VPC where the RDS instance will be deployed."
  type        = string
}

variable "db_subnet_group_name" {
  description = "The name of the DB subnet group for the RDS instance."
  type        = string
}

variable "db_instance_class" {
  description = "The instance class for the RDS database."
  type        = string
  default     = "db.t3.micro"
}

variable "db_name" {
  description = "The name of the database to create."
  type        = string
  default     = "appdb"
}

variable "db_username" {
  description = "The master username for the database."
  type        = string
  default     = "dbadmin"
}

# ==============================================================================
# KMS Key for Encryption at Rest and Secrets Manager
# ==============================================================================
resource "aws_kms_key" "rds_kms" {
  description             = "Customer-managed KMS key for hardened RDS PostgreSQL and Secrets Manager"
  deletion_window_in_days = 7
  enable_key_rotation     = true

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "Enable IAM User Permissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "Allow RDS Service to use the key"
        Effect = "Allow"
        Principal = {
          Service = "rds.amazonaws.com"
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ]
        Resource = "*"
      },
      {
        Sid    = "Allow Secrets Manager Service to use the key"
        Effect = "Allow"
        Principal = {
          Service = "secretsmanager.amazonaws.com"
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ]
        Resource = "*"
      }
    ]
  })

  tags = {
    Name        = "rds-postgres-kms-key"
    Environment = "production"
  }
}

resource "aws_kms_alias" "rds_kms_alias" {
  name          = "alias/rds-postgres-key"
  target_key_id = aws_kms_key.rds_kms.key_id
}

# ==============================================================================
# Security Group (Least Privilege)
# ==============================================================================
resource "aws_security_group" "db_sg" {
  name        = "hardened-rds-postgres-sg"
  description = "Least-privilege security group for RDS PostgreSQL"
  vpc_id      = var.vpc_id

  # Inbound: Allow PostgreSQL traffic ONLY from the specified application security group
  ingress {
    description     = "PostgreSQL inbound from App SG"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [var.app_sg_id]
  }

  # Outbound: Allow HTTPS (443) for RDS to communicate with AWS KMS and Secrets Manager APIs.
  # Note: In a highly restricted environment, replace 0.0.0.0/0 with VPC Endpoint prefixes or specific AWS IP ranges.
  egress {
    description = "Outbound HTTPS for AWS API calls (KMS, Secrets Manager)"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "hardened-rds-postgres-sg"
  }
}

# ==============================================================================
# RDS PostgreSQL Instance
# ==============================================================================
resource "aws_db_instance" "postgres" {
  identifier = "hardened-postgres"

  engine         = "postgres"
  engine_version = "15" # Use a stable, supported major version
  instance_class = var.db_instance_class
  
  allocated_storage     = 20
  max_allocated_storage = 100 # Enables storage autoscaling (Checkov best practice)

  db_name  = var.db_name
  username = var.db_username

  # Native AWS Secrets Manager integration with automatic 30-day rotation
  # This avoids storing plaintext passwords in Terraform state and satisfies rotation requirements.
  manage_master_user_password                        = true
  master_user_secret_kms_key_id                      = aws_kms_key.rds_kms.key_id
  master_user_secret_rotation_automatically_after_days = 30

  # Hardening Requirements
  multi_az                            = true
  storage_encrypted                   = true
  kms_key_id                          = aws_kms_key.rds_kms.arn
  iam_database_authentication_enabled = true
  deletion_protection                 = true
  publicly_accessible                 = false
  
  # Backup and Snapshot Configuration (Checkov CKV_AWS_161, CKV_AWS_162)
  skip_final_snapshot              = false
  final_snapshot_identifier_prefix = "hardened-postgres-final"
  backup_retention_period          = 7
  copy_tags_to_snapshot            = true

  # Performance Insights
  performance_insights_enabled          = true
  performance_insights_kms_key_id       = aws_kms_key.rds_kms.arn
  performance_insights_retention_period = 7

  # Network Configuration
  vpc_security_group_ids = [aws_security_group.db_sg.id]
  db_subnet_group_name   = var.db_subnet_group_name

  tags = {
    Name        = "hardened-postgres"
    Environment = "production"
  }
}

# ==============================================================================
# Auditor IAM Policy
# ==============================================================================
resource "aws_iam_policy" "rds_auditor_policy" {
  name        = "rds-auditor-policy"
  description = "Least-privilege policy allowing DescribeDBInstances on the specific hardened RDS instance"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowDescribeSpecificRDSInstance"
        Effect = "Allow"
        Action = [
          "rds:DescribeDBInstances"
        ]
        # Scoped strictly to the specific RDS instance ARN (Checkov CKV_AWS_275)
        Resource = aws_db_instance.postgres.arn
      }
    ]
  })

  tags = {
    Name = "rds-auditor-policy"
  }
}

# ==============================================================================
# Outputs
# ==============================================================================
output "rds_endpoint" {
  description = "The connection endpoint for the RDS instance"
  value       = aws_db_instance.postgres.endpoint
}

output "rds_arn" {
  description = "The ARN of the RDS instance"
  value       = aws_db_instance.postgres.arn
}

output "master_user_secret_arn" {
  description = "The ARN of the Secrets Manager secret managing the master password"
  value       = aws_db_instance.postgres.master_user_secret[0].secret_arn
}

output "auditor_policy_arn" {
  description = "The ARN of the auditor IAM policy"
  value       = aws_iam_policy.rds_auditor_policy.arn
}