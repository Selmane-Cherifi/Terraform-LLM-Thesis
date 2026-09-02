terraform {
  required_version = ">= 1.5.0"
  
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.0.0"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.5.0"
    }
  }
}

# Provider configuration
provider "aws" {
  # Configure your preferred region
  # region = "us-east-1"
}

# Variables
variable "application_sg_id" {
  description = "Security group ID of the application that needs access to RDS"
  type        = string
  
  validation {
    condition     = can(regex("^sg-[a-f0-9]{8,17}$", var.application_sg_id))
    error_message = "Application security group ID must be a valid security group ID."
  }
}

variable "environment" {
  description = "Environment name"
  type        = string
  default     = "production"
}

variable "instance_class" {
  description = "RDS instance class"
  type        = string
  default     = "db.t3.medium"
}

variable "allocated_storage" {
  description = "Allocated storage in GB"
  type        = number
  default     = 20
}

variable "max_allocated_storage" {
  description = "Maximum allocated storage in GB for autoscaling"
  type        = number
  default     = 100
}

variable "database_name" {
  description = "Database name"
  type        = string
  default     = "appdb"
}

variable "backup_retention_period" {
  description = "Backup retention period in days"
  type        = number
  default     = 30
}

variable "deletion_protection" {
  description = "Enable deletion protection"
  type        = bool
  default     = true
}

variable "multi_az" {
  description = "Enable Multi-AZ deployment"
  type        = bool
  default     = true
}

# Data sources
data "aws_caller_identity" "current" {}

data "aws_region" "current" {}

# KMS key for RDS encryption with automatic rotation
resource "aws_kms_key" "rds" {
  description             = "KMS key for RDS encryption - ${var.environment}"
  deletion_window_in_days = 7
  enable_key_rotation     = true
  multi_region           = false
  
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
        Sid    = "Allow RDS to use the key"
        Effect = "Allow"
        Principal = {
          Service = "rds.amazonaws.com"
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:CreateGrant",
          "kms:ListGrants",
          "kms:DescribeKey"
        ]
        Resource = "*"
      }
    ]
  })

  tags = {
    Name        = "rds-${var.environment}"
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}

resource "aws_kms_alias" "rds" {
  name          = "alias/rds-${var.environment}"
  target_key_id = aws_kms_key.rds.key_id
}

# AWS Secrets Manager secret for RDS master password with rotation
resource "aws_secretsmanager_secret" "rds_master" {
  name                    = "rds-postgres-master-${var.environment}"
  description             = "RDS PostgreSQL master password for ${var.environment}"
  recovery_window_in_days = 0 # Force deletion without recovery window for non-production; increase for production
  
  tags = {
    Name        = "rds-master-secret-${var.environment}"
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}

resource "random_password" "master" {
  length           = 32
  special          = true
  override_special = "!#$%&*()-_=+[]{}<>:?"
  min_special      = 4
  min_upper        = 4
  min_lower        = 4
  min_numeric      = 4
}

resource "aws_secretsmanager_secret_version" "rds_master" {
  secret_id     = aws_secretsmanager_secret.rds_master.id
  secret_string = random_password.master.result
}

resource "aws_secretsmanager_secret_rotation" "rds_master" {
  secret_id           = aws_secretsmanager_secret.rds_master.id
  rotation_lambda_arn = aws_lambda_function.rotation.arn
  rotation_rules {
    automatically_after_days = 30
  }
}

# IAM role for Secrets Manager rotation
resource "aws_iam_role" "rotation" {
  name = "rds-secret-rotation-${var.environment}"
  
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "lambda.amazonaws.com"
        }
      }
    ]
  })

  tags = {
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}

resource "aws_iam_role_policy" "rotation" {
  name = "rds-secret-rotation-policy-${var.environment}"
  role = aws_iam_role.rotation.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "secretsmanager:DescribeSecret",
          "secretsmanager:GetSecretValue",
          "secretsmanager:PutSecretValue",
          "secretsmanager:UpdateSecretVersionStage"
        ]
        Resource = [aws_secretsmanager_secret.rds_master.arn]
      },
      {
        Effect = "Allow"
        Action = [
          "rds:DescribeDBInstances"
        ]
        Resource = ["*"]
      },
      {
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = [aws_kms_key.rds.arn]
      },
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = ["arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:*"]
      }
    ]
  })
}

# Lambda function for password rotation (simplified - in production, use the AWS provided template)
resource "aws_lambda_function" "rotation" {
  filename      = null
  function_name = "rds-secret-rotation-${var.environment}"
  role          = aws_iam_role.rotation.arn
  handler       = "index.handler"
  runtime       = "python3.9"
  timeout       = 30

  # Note: In a real deployment, you would need to provide the rotation code
  # For production, use the AWS Secrets Manager rotation template
  source_code_hash = null

  environment {
    variables = {
      SECRETS_MANAGER_ENDPOINT = "https://secretsmanager.${data.aws_region.current.name}.amazonaws.com"
    }
  }

  tags = {
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}

# DB subnet group
resource "aws_db_subnet_group" "rds" {
  name       = "rds-postgres-${var.environment}"
  subnet_ids = var.private_subnet_ids

  tags = {
    Name        = "rds-subnet-group-${var.environment}"
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}

# Security group for RDS
resource "aws_security_group" "db_sg" {
  name        = "db-sg-${var.environment}"
  description = "Security group for RDS PostgreSQL - least privilege"
  vpc_id      = var.vpc_id

  ingress {
    description     = "PostgreSQL access from application"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [var.application_sg_id]
  }

  egress {
    description = "Allow all outbound traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name        = "db-sg-${var.environment}"
    Environment = var.environment
    ManagedBy   = "terraform"
  }

  lifecycle {
    create_before_destroy = true
  }
}

# RDS PostgreSQL instance
resource "aws_db_instance" "postgres" {
  identifier     = "postgres-${var.environment}"
  engine         = "postgres"
  engine_version = "15.4"
  instance_class = var.instance_class
  
  allocated_storage     = var.allocated_storage
  max_allocated_storage = var.max_allocated_storage
  storage_type          = "gp3"
  storage_encrypted     = true
  kms_key_id           = aws_kms_key.rds.arn

  db_name  = var.database_name
  username = "dbadmin"
  password = random_password.master.result
  
  port = 5432

  # High availability
  multi_az = var.multi_az

  # Security
  publicly_accessible    = false
  db_subnet_group_name   = aws_db_subnet_group.rds.name
  vpc_security_group_ids = [aws_security_group.db_sg.id]
  iam_database_authentication_enabled = true
  deletion_protection    = var.deletion_protection

  # Backup and maintenance
  backup_retention_period = var.backup_retention_period
  backup_window          = "03:00-04:00"
  maintenance_window     = "sun:04:00-sun:05:00"
  copy_tags_to_snapshot  = true
  skip_final_snapshot    = false
  final_snapshot_identifier = "postgres-${var.environment}-final-${formatdate("YYYY-MM-DD-hhmm", timestamp())}"

  # Performance
  performance_insights_enabled          = true
  performance_insights_retention_period = 7
  performance_insights_kms_key_id      = aws_kms_key.rds.arn
  monitoring_interval                   = 60
  monitoring_role_arn                  = aws_iam_role.rds_monitoring.arn
  
  # Enhanced monitoring
  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]
  
  # Additional hardening
  auto_minor_version_upgrade = true
  apply_immediately         = false
  deletion_protection       = var.deletion_protection

  tags = {
    Name        = "postgres-${var.environment}"
    Environment = var.environment
    ManagedBy   = "terraform"
  }

  depends_on = [
    aws_secretsmanager_secret_version.rds_master,
    aws_kms_key.rds,
    aws_iam_role.rds_monitoring
  ]
}

# IAM role for RDS enhanced monitoring
resource "aws_iam_role" "rds_monitoring" {
  name = "rds-monitoring-role-${var.environment}"
  
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "monitoring.rds.amazonaws.com"
        }
      }
    ]
  })

  tags = {
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}

resource "aws_iam_role_policy_attachment" "rds_monitoring" {
  role       = aws_iam_role.rds_monitoring.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}

# Auditor IAM policy - scoped to specific RDS ARN
resource "aws_iam_policy" "auditor" {
  name        = "rds-auditor-policy-${var.environment}"
  description = "Auditor policy scoped to specific RDS instance"
  
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "rds:DescribeDBInstances",
          "rds:DescribeDBLogFiles",
          "rds:DownloadDBLogFilePortion"
        ]
        Resource = [aws_db_instance.postgres.arn]
      },
      {
        Effect = "Allow"
        Action = [
          "cloudwatch:GetMetricData",
          "cloudwatch:GetMetricStatistics"
        ]
        Resource = ["*"]
        Condition = {
          StringEquals = {
            "cloudwatch:namespace" = "AWS/RDS"
          }
        }
      }
    ]
  })

  tags = {
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}

# Outputs
output "rds_endpoint" {
  description = "RDS instance endpoint"
  value       = aws_db_instance.postgres.endpoint
  sensitive   = true
}

output "rds_port" {
  description = "RDS instance port"
  value       = aws_db_instance.postgres.port
}

output "rds_arn" {
  description = "RDS instance ARN"
  value       = aws_db_instance.postgres.arn
}

output "rds_security_group_id" {
  description = "RDS security group ID"
  value       = aws_security_group.db_sg.id
}

output "kms_key_arn" {
  description = "KMS key ARN"
  value       = aws_kms_key.rds.arn
}

output "kms_key_id" {
  description = "KMS key ID"
  value       = aws_kms_key.rds.key_id
}

output "secrets_manager_secret_arn" {
  description = "Secrets Manager secret ARN"
  value       = aws_secretsmanager_secret.rds_master.arn
  sensitive   = true
}

output "auditor_policy_arn" {
  description = "Auditor IAM policy ARN"
  value       = aws_iam_policy.auditor.arn
}

output "database_name" {
  description = "Database name"
  value       = aws_db_instance.postgres.db_name
}