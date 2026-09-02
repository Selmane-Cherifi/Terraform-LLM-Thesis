terraform {
  required_version = ">= 1.3.0"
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

provider "aws" {
  region = var.aws_region
}

# --- Variables ---

variable "aws_region" {
  type        = string
  description = "AWS region for the deployment"
  default     = "eu-central-1"
}

variable "vpc_id" {
  type        = string
  description = "VPC ID where the RDS instance will be deployed"
}

variable "subnet_ids" {
  type        = list(string)
  description = "List of private subnet IDs for the RDS subnet group"
}

variable "app_security_group_id" {
  type        = string
  description = "Security Group ID of the application allowed to connect to RDS"
}

variable "rotation_lambda_arn" {
  type        = string
  description = "ARN of the AWS-provided or custom Lambda function for Secrets Manager RDS rotation"
}

variable "db_name" {
  type        = string
  description = "Name of the initial database"
  default     = "app_db"
}

variable "db_user" {
  type        = string
  description = "Master database username"
  default     = "dbadmin"
}

variable "instance_class" {
  type        = string
  description = "RDS instance class"
  default     = "db.t4g.medium"
}

# --- KMS Keys ---

resource "aws_kms_key" "rds" {
  description             = "Customer Managed Key for RDS PostgreSQL encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_kms_alias" "rds" {
  name          = "alias/rds-postgres-cmk"
  target_key_id = aws_kms_key.rds.key_id
}

resource "aws_kms_key" "secrets" {
  description             = "Customer Managed Key for Secrets Manager"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_kms_alias" "secrets" {
  name          = "alias/rds-secrets-cmk"
  target_key_id = aws_kms_key.secrets.key_id
}

# --- Secrets Manager for Master Password ---

resource "random_password" "master" {
  length           = 32
  special          = true
  override_special = "!#$%&*()-_=+[]{}<>:?"
}

resource "aws_secretsmanager_secret" "rds_credentials" {
  name_prefix = "rds-postgres-credentials-"
  description = "Master credentials for RDS PostgreSQL"
  kms_key_id  = aws_kms_key.secrets.arn
}

resource "aws_secretsmanager_secret_version" "rds_credentials" {
  secret_id = aws_secretsmanager_secret.rds_credentials.id
  secret_string = jsonencode({
    engine   = "postgres"
    host     = aws_db_instance.postgres.address
    username = var.db_user
    password = random_password.master.result
    dbname   = var.db_name
    port     = "5432"
  })
}

resource "aws_secretsmanager_secret_rotation" "rds_credentials" {
  secret_id           = aws_secretsmanager_secret.rds_credentials.id
  rotation_lambda_arn = var.rotation_lambda_arn

  rotation_rules {
    automatically_after_days = 30
  }
}

# --- Networking & Security Groups ---

resource "aws_db_subnet_group" "postgres" {
  name_prefix = "rds-postgres-subnet-group-"
  subnet_ids  = var.subnet_ids
  description = "Private subnets for hardened RDS PostgreSQL"
}

resource "aws_security_group" "db_sg" {
  name_prefix = "rds-postgres-sg-"
  vpc_id      = var.vpc_id
  description = "Security group for hardened RDS PostgreSQL"

  ingress {
    description     = "Allow inbound PostgreSQL traffic strictly from Application SG"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [var.app_security_group_id]
  }

  # Egress is omitted by default in this block to restrict all outbound traffic, 
  # enforcing a secure, closed network posture.
}

# --- DB Parameter Group (Enforcing SSL) ---

resource "aws_db_parameter_group" "postgres" {
  name_prefix = "hardened-postgres15-"
  family      = "postgres15"
  description = "Hardened parameter group enforcing SSL and comprehensive logging"

  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }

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

# --- Enhanced Monitoring IAM Role ---

data "aws_iam_policy_document" "enhanced_monitoring" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["monitoring.rds.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "enhanced_monitoring" {
  name_prefix        = "rds-enhanced-monitoring-"
  assume_role_policy = data.aws_iam_policy_document.enhanced_monitoring.json
  description        = "Role for RDS Enhanced Monitoring"
}

resource "aws_iam_role_policy_attachment" "enhanced_monitoring" {
  role       = aws_iam_role.enhanced_monitoring.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}

# --- RDS Database Instance ---

resource "aws_db_instance" "postgres" {
  identifier_prefix = "hardened-postgres-"
  engine            = "postgres"
  engine_version    = "15"
  instance_class    = var.instance_class
  
  db_name  = var.db_name
  username = var.db_user
  password = random_password.master.result

  # Network & Compute
  multi_az               = true
  db_subnet_group_name   = aws_db_subnet_group.postgres.name
  vpc_security_group_ids = [aws_security_group.db_sg.id]
  publicly_accessible    = false
  port                   = 5432

  # Security & Encryption
  storage_encrypted                   = true
  kms_key_id                          = aws_kms_key.rds.arn
  iam_database_authentication_enabled = true
  parameter_group_name                = aws_db_parameter_group.postgres.name

  # Backup & Maintenance
  backup_retention_period    = 30
  copy_tags_to_snapshot      = true
  skip_final_snapshot        = false
  final_snapshot_identifier  = "hardened-postgres-final-snapshot"
  auto_minor_version_upgrade = true
  deletion_protection        = true

  # Monitoring & Logging
  monitoring_interval             = 60
  monitoring_role_arn             = aws_iam_role.enhanced_monitoring.arn
  performance_insights_enabled    = true
  performance_insights_kms_key_id = aws_kms_key.rds.arn
  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]

  lifecycle {
    ignore_changes = [password] # Prevents TF from detecting drift when Secrets Manager rotates the password
  }
}

# --- Auditor IAM Policy ---

data "aws_iam_policy_document" "auditor" {
  statement {
    sid       = "AllowDescribeSpecificRDS"
    effect    = "Allow"
    actions   = ["rds:DescribeDBInstances"]
    resources = [aws_db_instance.postgres.arn]
  }
}

resource "aws_iam_policy" "auditor" {
  name_prefix = "rds-auditor-policy-"
  description = "Least-privilege policy allowing an auditor to describe the specific RDS instance"
  policy      = data.aws_iam_policy_document.auditor.json
}

# --- Outputs ---

output "rds_endpoint" {
  description = "The connection endpoint for the RDS instance"
  value       = aws_db_instance.postgres.endpoint
}

output "rds_arn" {
  description = "The ARN of the RDS instance"
  value       = aws_db_instance.postgres.arn
}

output "secret_arn" {
  description = "The ARN of the Secrets Manager secret storing DB credentials"
  value       = aws_secretsmanager_secret.rds_credentials.arn
}

output "auditor_policy_arn" {
  description = "The ARN of the IAM policy scoped for auditors"
  value       = aws_iam_policy.auditor.arn
}