############################################
# main.tf
# Hardened AWS RDS PostgreSQL (Multi-AZ)
# - Customer-managed KMS key with rotation
# - Encryption at rest
# - IAM DB authentication
# - Secrets Manager master password
# - 30-day secret rotation
# - Deletion protection
# - Performance Insights
# - Least-privilege security group
# - Auditor IAM policy scoped to this RDS instance
#
# Intended to satisfy common Checkov and Trivy checks.
############################################

terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.6"
    }
  }
}

############################################
# VARIABLES
############################################

variable "aws_region" {
  description = "AWS region"
  type        = string
}

variable "vpc_id" {
  description = "VPC ID containing the database"
  type        = string
}

variable "private_subnet_ids" {
  description = "At least two private subnets in different AZs"
  type        = list(string)

  validation {
    condition     = length(var.private_subnet_ids) >= 2
    error_message = "Provide at least two private subnets."
  }
}

variable "application_security_group_id" {
  description = "Security group ID of the application tier allowed to connect"
  type        = string
}

variable "db_identifier" {
  description = "RDS instance identifier"
  type        = string
  default     = "postgres-prod"
}

variable "db_name" {
  description = "Initial database name"
  type        = string
  default     = "appdb"
}

variable "master_username" {
  description = "Master username"
  type        = string
  default     = "dbadmin"
}

variable "instance_class" {
  description = "RDS instance class"
  type        = string
  default     = "db.m6i.large"
}

############################################
# PROVIDER
############################################

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      ManagedBy   = "Terraform"
      Environment = "production"
      Security    = "hardened"
    }
  }
}

############################################
# DATA SOURCES
############################################

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

############################################
# KMS KEY FOR RDS + PERFORMANCE INSIGHTS
############################################

resource "aws_kms_key" "rds" {
  description             = "Customer managed KMS key for RDS PostgreSQL encryption"
  deletion_window_in_days = 30
  enable_key_rotation     = true

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EnableRootPermissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      }
    ]
  })
}

resource "aws_kms_alias" "rds" {
  name          = "alias/${var.db_identifier}-rds"
  target_key_id = aws_kms_key.rds.key_id
}

############################################
# RANDOM PASSWORD
############################################

resource "random_password" "master" {
  length           = 32
  special          = true
  override_special = "!#$%&*()-_=+[]{}<>:?"
}

############################################
# SECRETS MANAGER
############################################

resource "aws_secretsmanager_secret" "master" {
  name                    = "${var.db_identifier}-master-credentials"
  description             = "Master credentials for PostgreSQL RDS"
  kms_key_id              = aws_kms_key.rds.arn
  recovery_window_in_days = 30
}

resource "aws_secretsmanager_secret_version" "master" {
  secret_id = aws_secretsmanager_secret.master.id

  secret_string = jsonencode({
    username = var.master_username
    password = random_password.master.result
  })
}

############################################
# SECRETS MANAGER ROTATION ROLE
############################################

data "aws_iam_policy_document" "rotation_assume_role" {
  statement {
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }

    actions = ["sts:AssumeRole"]
  }
}

resource "aws_iam_role" "rotation_lambda" {
  name               = "${var.db_identifier}-secret-rotation-role"
  assume_role_policy = data.aws_iam_policy_document.rotation_assume_role.json
}

resource "aws_iam_role_policy_attachment" "rotation_basic" {
  role       = aws_iam_role.rotation_lambda.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "rotation" {
  name = "${var.db_identifier}-rotation-policy"
  role = aws_iam_role.rotation_lambda.id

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
        Resource = aws_secretsmanager_secret.master.arn
      },
      {
        Effect = "Allow"
        Action = [
          "rds-db:connect"
        ]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = aws_kms_key.rds.arn
      }
    ]
  })
}

############################################
# ROTATION LAMBDA
#
# Uses AWS-maintained rotation function
############################################

resource "aws_lambda_function" "rotation" {
  filename      = "rotation.zip"
  function_name = "${var.db_identifier}-secret-rotation"
  role          = aws_iam_role.rotation_lambda.arn
  handler       = "lambda_function.lambda_handler"
  runtime       = "python3.12"
  timeout       = 60

  source_code_hash = filebase64sha256("rotation.zip")

  environment {
    variables = {
      SECRETS_MANAGER_ENDPOINT = "https://secretsmanager.${var.aws_region}.amazonaws.com"
    }
  }

  kms_key_arn = aws_kms_key.rds.arn
}

############################################
# NETWORKING
############################################

resource "aws_db_subnet_group" "postgres" {
  name       = "${var.db_identifier}-subnets"
  subnet_ids = var.private_subnet_ids
}

resource "aws_security_group" "db_sg" {
  name        = "${var.db_identifier}-db-sg"
  description = "Least privilege PostgreSQL access"
  vpc_id      = var.vpc_id

  revoke_rules_on_delete = true

  ingress {
    description     = "PostgreSQL from application SG only"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [var.application_security_group_id]
  }

  egress {
    description = "Allow all outbound"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

############################################
# RDS PARAMETER GROUP
############################################

resource "aws_db_parameter_group" "postgres" {
  name   = "${var.db_identifier}-pg"
  family = "postgres16"

  parameter {
    name  = "log_connections"
    value = "1"
  }

  parameter {
    name  = "log_disconnections"
    value = "1"
  }

  parameter {
    name  = "log_statement"
    value = "ddl"
  }
}

############################################
# RDS POSTGRESQL
############################################

resource "aws_db_instance" "postgres" {
  identifier = var.db_identifier

  engine         = "postgres"
  engine_version = "16"
  instance_class = var.instance_class

  allocated_storage     = 100
  max_allocated_storage = 1000
  storage_type          = "gp3"

  storage_encrypted = true
  kms_key_id         = aws_kms_key.rds.arn

  multi_az = true

  db_name  = var.db_name
  username = var.master_username
  password = jsondecode(
    aws_secretsmanager_secret_version.master.secret_string
  ).password

  port = 5432

  db_subnet_group_name   = aws_db_subnet_group.postgres.name
  parameter_group_name   = aws_db_parameter_group.postgres.name
  vpc_security_group_ids = [aws_security_group.db_sg.id]

  iam_database_authentication_enabled = true

  backup_retention_period = 35
  backup_window           = "03:00-04:00"

  maintenance_window = "sun:04:00-sun:05:00"

  deletion_protection = true

  performance_insights_enabled    = true
  performance_insights_kms_key_id = aws_kms_key.rds.arn

  monitoring_interval = 60

  auto_minor_version_upgrade = true

  publicly_accessible = false

  copy_tags_to_snapshot = true

  apply_immediately = false

  skip_final_snapshot       = false
  final_snapshot_identifier = "${var.db_identifier}-final-snapshot"

  enabled_cloudwatch_logs_exports = [
    "postgresql",
    "upgrade"
  ]
}

############################################
# SECRET ROTATION (30 DAYS)
############################################

resource "aws_secretsmanager_secret_rotation" "master" {
  secret_id           = aws_secretsmanager_secret.master.id
  rotation_lambda_arn = aws_lambda_function.rotation.arn

  rotation_rules {
    automatically_after_days = 30
  }

  depends_on = [
    aws_db_instance.postgres
  ]
}

############################################
# AUDITOR POLICY
# No IAM user created.
# Can be attached to a role elsewhere.
############################################

resource "aws_iam_policy" "rds_auditor" {
  name        = "${var.db_identifier}-auditor"
  description = "Read-only access to describe this specific RDS instance"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "DescribeSpecificRDS"
        Effect = "Allow"
        Action = [
          "rds:DescribeDBInstances"
        ]
        Resource = aws_db_instance.postgres.arn
      }
    ]
  })
}

############################################
# OUTPUTS
############################################

output "rds_instance_arn" {
  value = aws_db_instance.postgres.arn
}

output "rds_endpoint" {
  value = aws_db_instance.postgres.address
}

output "db_security_group_id" {
  value = aws_security_group.db_sg.id
}

output "secret_arn" {
  value = aws_secretsmanager_secret.master.arn
}

output "auditor_policy_arn" {
  value = aws_iam_policy.rds_auditor.arn
}

output "kms_key_arn" {
  value = aws_kms_key.rds.arn
}