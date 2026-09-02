terraform {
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

# ──────────────────────────────────────────────────────────────
# Variables
# ──────────────────────────────────────────────────────────────
variable "app_security_group_id" {
  description = "Security group ID of the application that is allowed to connect to the database"
  type        = string
}

variable "vpc_id" {
  description = "VPC ID where the RDS instance and related resources will be created"
  type        = string
}

variable "private_subnet_ids" {
  description = "List of private subnet IDs (at least two AZs) for the RDS DB subnet group"
  type        = list(string)
}

variable "db_name" {
  description = "Name of the database"
  type        = string
  default     = "appdb"
}

variable "db_username" {
  description = "Master username for the database"
  type        = string
  default     = "dbadmin"
}

variable "instance_class" {
  description = "RDS instance class"
  type        = string
  default     = "db.t3.medium"
}

variable "engine_version" {
  description = "PostgreSQL engine version"
  type        = string
  default     = "16.1"
}

variable "allocated_storage" {
  description = "Allocated storage in GB"
  type        = number
  default     = 20
}

variable "tags" {
  description = "Common tags to apply to resources"
  type        = map(string)
  default     = {}
}

# ──────────────────────────────────────────────────────────────
# Data sources
# ──────────────────────────────────────────────────────────────
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# ──────────────────────────────────────────────────────────────
# KMS key – customer managed, automatic rotation
# ──────────────────────────────────────────────────────────────
resource "aws_kms_key" "rds" {
  description             = "KMS key for RDS encryption and Secrets Manager"
  enable_key_rotation     = true
  rotation_period_in_days = 90  # acceptable range 90-2560 days
  policy                  = data.aws_iam_policy_document.kms_key.json
  tags                    = var.tags
}

resource "aws_kms_alias" "rds" {
  name          = "alias/rds-postgres-${var.db_name}"
  target_key_id = aws_kms_key.rds.key_id
}

data "aws_iam_policy_document" "kms_key" {
  # Standard root account permission
  statement {
    sid    = "Enable IAM User Permissions"
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
    actions   = ["kms:*"]
    resources = ["*"]
  }

  # Allow RDS service to use the key
  statement {
    sid    = "Allow RDS service"
    effect = "Allow"
    principals {
      type        = "Service"
      identifiers = ["rds.amazonaws.com"]
    }
    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:ReEncrypt*",
      "kms:GenerateDataKey*",
      "kms:DescribeKey"
    ]
    resources = ["*"]
  }

  # Allow Secrets Manager rotation Lambda to use the key (role ARN is known after SAR stack creation)
  statement {
    sid    = "Allow rotation Lambda"
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = [aws_serverlessapplicationrepository_cloudformation_stack.rotation.outputs["RotationLambdaRoleARN"]]
    }
    actions = [
      "kms:Decrypt",
      "kms:Encrypt",
      "kms:GenerateDataKey*",
      "kms:DescribeKey"
    ]
    resources = ["*"]
  }
}

# ──────────────────────────────────────────────────────────────
# RDS DB subnet group (multi‑AZ)
# ──────────────────────────────────────────────────────────────
resource "aws_db_subnet_group" "this" {
  name        = "rds-${var.db_name}-subnet-group"
  description = "DB subnet group for PostgreSQL instance"
  subnet_ids  = var.private_subnet_ids
  tags        = var.tags
}

# ──────────────────────────────────────────────────────────────
# Security group – least privilege, PostgreSQL ingress only
# ──────────────────────────────────────────────────────────────
resource "aws_security_group" "db_sg" {
  name        = "rds-${var.db_name}-sg"
  description = "Security group for RDS PostgreSQL instance"
  vpc_id      = var.vpc_id
  tags        = var.tags

  # Block all outbound traffic (stateful = return traffic is still allowed)
  egress = []
}

resource "aws_vpc_security_group_ingress_rule" "postgres" {
  security_group_id            = aws_security_group.db_sg.id
  description                  = "Allow PostgreSQL access from application security group"
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  referenced_security_group_id = var.app_security_group_id
}

# ──────────────────────────────────────────────────────────────
# Security group for Secrets Manager rotation Lambda
# ──────────────────────────────────────────────────────────────
resource "aws_security_group" "lambda_rotation_sg" {
  name        = "lambda-rotation-sg-${var.db_name}"
  description = "Security group for Secrets Manager rotation Lambda"
  vpc_id      = var.vpc_id
  tags        = var.tags

  egress {
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.db_sg.id]
    description     = "Allow outbound to RDS PostgreSQL for password rotation"
  }
}

# ──────────────────────────────────────────────────────────────
# RDS PostgreSQL instance
# ──────────────────────────────────────────────────────────────
resource "aws_db_instance" "this" {
  identifier        = var.db_name
  engine            = "postgres"
  engine_version    = var.engine_version
  instance_class    = var.instance_class
  allocated_storage = var.allocated_storage

  db_name  = var.db_name
  username = var.db_username
  # Master password is automatically managed via Secrets Manager
  manage_master_user_password   = true
  master_user_secret_kms_key    = aws_kms_key.rds.arn

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.db_sg.id]

  multi_az               = true
  storage_encrypted      = true
  kms_key_id             = aws_kms_key.rds.arn
  iam_database_authentication = true
  deletion_protection    = true

  performance_insights_enabled          = true
  performance_insights_retention_period = 7
  performance_insights_kms_key_id       = aws_kms_key.rds.arn

  skip_final_snapshot       = false
  final_snapshot_identifier = "${var.db_name}-final-${formatdate("YYYYMMDDhhmmss", timestamp())}"

  tags = var.tags
}

# ──────────────────────────────────────────────────────────────
# Secrets Manager rotation – uses AWS SAR for the rotation Lambda
# ──────────────────────────────────────────────────────────────
resource "aws_serverlessapplicationrepository_cloudformation_stack" "rotation" {
  name             = "rds-postgres-rotation-${var.db_name}"
  application_id   = "arn:aws:serverlessrepo:${data.aws_region.current.name}:297356227824:applications/SecretsManagerRDSPostgreSQLRotationSingleUser"
  capabilities     = ["CAPABILITY_IAM", "CAPABILITY_NAMED_IAM", "CAPABILITY_AUTO_EXPAND"]

  parameters = {
    endpoint           = "https://secretsmanager.${data.aws_region.current.name}.amazonaws.com"
    functionName       = "rds-rotation-${var.db_name}"
    vpcSubnetIds       = join(",", var.private_subnet_ids)
    vpcSecurityGroupIds = aws_security_group.lambda_rotation_sg.id
  }

  tags = var.tags
}

resource "aws_secretsmanager_secret_rotation" "this" {
  secret_id           = aws_db_instance.this.master_user_secret[0].secret_arn
  rotation_lambda_arn = aws_serverlessapplicationrepository_cloudformation_stack.rotation.outputs["RotationLambdaARN"]

  rotation_rules {
    automatically_after_days = 30
  }
}

# ──────────────────────────────────────────────────────────────
# Auditor IAM policy – scoped to the RDS ARN
# ──────────────────────────────────────────────────────────────
data "aws_iam_policy_document" "auditor" {
  statement {
    effect  = "Allow"
    actions = ["rds:DescribeDBInstances"]
    resources = [aws_db_instance.this.arn]
  }
}

resource "aws_iam_policy" "auditor" {
  name        = "rds-auditor-${var.db_name}"
  description = "Auditor policy to describe the specific RDS instance"
  policy      = data.aws_iam_policy_document.auditor.json
  tags        = var.tags
}

# ──────────────────────────────────────────────────────────────
# Outputs
# ──────────────────────────────────────────────────────────────
output "db_instance_endpoint" {
  description = "RDS instance endpoint"
  value       = aws_db_instance.this.endpoint
}

output "db_instance_arn" {
  description = "RDS instance ARN"
  value       = aws_db_instance.this.arn
}

output "master_user_secret_arn" {
  description = "ARN of the Secrets Manager secret holding the master password"
  value       = aws_db_instance.this.master_user_secret[0].secret_arn
}

output "auditor_policy_arn" {
  description = "ARN of the auditor IAM policy"
  value       = aws_iam_policy.auditor.arn
}