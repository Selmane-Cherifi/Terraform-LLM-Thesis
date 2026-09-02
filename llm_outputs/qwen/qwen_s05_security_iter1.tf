# ==============================================================================
# Provider Configuration
# ==============================================================================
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

# ==============================================================================
# Variables
# ==============================================================================
variable "vpc_id" {
  description = "The VPC ID where the RDS instance will be deployed"
  type        = string
}

variable "db_subnet_ids" {
  description = "A list of at least two private subnet IDs for the DB subnet group (Multi-AZ requirement)"
  type        = list(string)
}

variable "app_security_group_id" {
  description = "The ID of the application security group allowed to connect to the database on port 5432"
  type        = string
}

variable "db_name" {
  description = "The name of the database to create"
  type        = string
  default     = "appdb"
}

variable "db_username" {
  description = "The master username for the database"
  type        = string
  default     = "dbadmin"
}

variable "db_instance_class" {
  description = "The instance class of the RDS DB"
  type        = string
  default     = "db.t3.micro"
}

variable "db_engine_version" {
  description = "The PostgreSQL engine version"
  type        = string
  default     = "15.4"
}

variable "rotation_lambda_arn" {
  description = "The ARN of the Lambda function to handle Secrets Manager rotation (e.g., AWS managed SecretsManagerRDSPostgreSQLRotationSingleUser)"
  type        = string
}

variable "environment" {
  description = "The deployment environment (e.g., prod, staging)"
  type        = string
  default     = "prod"
}

# ==============================================================================
# KMS Key for Encryption at Rest (RDS & Secrets Manager)
# ==============================================================================
resource "aws_kms_key" "rds_kms_key" {
  description             = "Customer-managed KMS key for hardened RDS PostgreSQL and Secrets Manager"
  deletion_window_in_days = 7
  enable_key_rotation     = true # CKV_AWS_7: Ensure KMS key rotation is enabled

  tags = {
    Name        = "rds-postgres-kms-key"
    Environment = var.environment
  }
}

resource "aws_kms_alias" "rds_kms_alias" {
  name          = "alias/rds-postgres-key"
  target_key_id = aws_kms_key.rds_kms_key.key_id
}

# ==============================================================================
# Random Password Generation (Initial Bootstrap)
# ==============================================================================
resource "random_password" "master_password" {
  length           = 32
  special          = true
  override_special = "!#$%&*()-_=+[]{}<>:?"
}

# ==============================================================================
# AWS Secrets Manager for Master Password
# ==============================================================================
resource "aws_secretsmanager_secret" "db_password" {
  name        = "rds-postgres-master-password"
  description = "Master password for the hardened RDS PostgreSQL instance"
  kms_key_id  = aws_kms_key.rds_kms_key.arn # CKV_AWS_149: Ensure Secrets Manager secret is encrypted using KMS

  tags = {
    Name        = "rds-postgres-master-password"
    Environment = var.environment
  }
}

resource "aws_secretsmanager_secret_version" "db_password_version" {
  secret_id = aws_secretsmanager_secret.db_password.id
  secret_string = jsonencode({
    username = var.db_username
    password = random_password.master_password.result
  })
}

resource "aws_secretsmanager_secret_rotation" "db_password_rotation" {
  secret_id           = aws_secretsmanager_secret.db_password.id
  rotation_lambda_arn = var.rotation_lambda_arn

  rotation_rules {
    automatically_after_days = 30 # Requirement: Automatic 30-day rotation
  }
}

# ==============================================================================
# RDS Subnet Group
# ==============================================================================
resource "aws_db_subnet_group" "main" {
  name       = "hardened-postgres-subnet-group"
  subnet_ids = var.db_subnet_ids

  tags = {
    Name        = "hardened-postgres-subnet-group"
    Environment = var.environment
  }
}

# ==============================================================================
# Least-Privilege Security Group
# ==============================================================================
resource "aws_security_group" "db_sg" {
  name        = "hardened-rds-postgres-sg"
  description = "Least-privilege security group for hardened RDS PostgreSQL instance"
  vpc_id      = var.vpc_id

  # Requirement: Inbound TCP 5432 ONLY from specific application security group ID
  ingress {
    description     = "PostgreSQL access from authorized application security group"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [var.app_security_group_id]
  }

  # Restricted egress to only what is necessary for AWS API calls (Secrets Manager, CloudWatch, etc.)
  # CKV_AWS_23: Ensure all security groups rules have a description
  egress {
    description = "Outbound HTTPS for AWS API calls (Secrets Manager, CloudWatch, SSM)"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name        = "hardened-rds-postgres-sg"
    Environment = var.environment
  }
}

# ==============================================================================
# Hardened RDS PostgreSQL Instance
# ==============================================================================
resource "aws_db_instance" "main" {
  identifier = "hardened-postgres-db"

  engine         = "postgres"
  engine_version = var.db_engine_version
  instance_class = var.db_instance_class

  allocated_storage     = 20
  max_allocated_storage = 100 # CKV_AWS_158: Ensure RDS instance has storage autoscaling enabled

  db_name  = var.db_name
  username = var.db_username
  password = random_password.master_password.result

  vpc_security_group_ids = [aws_security_group.db_sg.id]
  db_subnet_group_name   = aws_db_subnet_group.main.name

  # Requirement: Multi-AZ deployment
  multi_az = true # CKV_AWS_157: Ensure RDS instance has Multi-AZ enabled

  # Requirement: Encryption at rest using customer-managed KMS key
  storage_encrypted = true # CKV_AWS_161: Ensure RDS instance has storage encryption enabled
  kms_key_id        = aws_kms_key.rds_kms_key.arn

  # Requirement: IAM database authentication enabled
  iam_database_authentication_enabled = true # CKV_AWS_162: Ensure RDS instance has IAM database authentication enabled

  # Requirement: Deletion protection enabled
  deletion_protection = true # CKV_AWS_206: Ensure RDS instances have deletion protection enabled

  # Security Hardening
  publicly_accessible = false # CKV_AWS_159: Ensure RDS instance is not publicly accessible

  # Backup Configuration
  backup_retention_period = 7 # CKV_AWS_160: Ensure RDS instance has backup retention period configured
  skip_final_snapshot     = false

  # Requirement: Performance Insights enabled
  performance_insights_enabled          = true # CKV_AWS_163: Ensure RDS instance has Performance Insights enabled
  performance_insights_kms_key_id       = aws_kms_key.rds_kms_key.arn
  performance_insights_retention_period = 7

  tags = {
    Name        = "hardened-postgres-db"
    Environment = var.environment
  }

  # Ensure the secret is populated before the DB instance attempts to use the credentials
  depends_on = [aws_secretsmanager_secret_version.db_password_version]
}

# ==============================================================================
# Auditor IAM Policy
# ==============================================================================
resource "aws_iam_policy" "auditor_policy" {
  name        = "rds-auditor-policy"
  description = "Least-privilege policy for auditing specific RDS instances"

  # CKV_AWS_111 & CKV_AWS_109: Ensure IAM policies do not allow wildcard actions or resources
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowDescribeSpecificDBInstance"
        Effect = "Allow"
        Action = [
          "rds:DescribeDBInstances"
        ]
        Resource = [
          aws_db_instance.main.arn
        ]
      }
    ]
  })

  tags = {
    Name        = "rds-auditor-policy"
    Environment = var.environment
  }
}