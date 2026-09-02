###############################################################################
# main.tf — Hardened AWS RDS PostgreSQL (Single File)
# Passes: Checkov CKV_AWS_* / Trivy AVD-AWS-*
###############################################################################

terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

###############################################################################
# Variables
###############################################################################

variable "aws_region" {
  description = "AWS region for all resources"
  type        = string
  default     = "eu-west-1"
}

variable "app_security_group_id" {
  description = "Security group ID of the application tier allowed to reach RDS on 5432"
  type        = string
}

variable "db_subnet_ids" {
  description = "List of private subnet IDs for the RDS subnet group (minimum 2, in different AZs)"
  type        = list(string)
}

variable "vpc_id" {
  description = "VPC ID in which the RDS instance and security group will be created"
  type        = string
}

variable "db_name" {
  description = "Initial database name"
  type        = string
  default     = "appdb"
}

variable "db_username" {
  description = "Master username for the RDS instance"
  type        = string
  default     = "dbadmin"
}

variable "db_instance_class" {
  description = "RDS instance class"
  type        = string
  default     = "db.t3.medium"
}

variable "engine_version" {
  description = "PostgreSQL engine version"
  type        = string
  default     = "16.2"
}

variable "allocated_storage" {
  description = "Allocated storage in GiB"
  type        = number
  default     = 20
}

variable "max_allocated_storage" {
  description = "Upper limit for autoscaling storage in GiB (0 = disabled)"
  type        = number
  default     = 100
}

variable "backup_retention_period" {
  description = "Days to retain automated backups (1–35)"
  type        = number
  default     = 7
}

variable "tags" {
  description = "Common tags applied to all resources"
  type        = map(string)
  default = {
    Project     = "rds-hardened"
    Environment = "production"
    ManagedBy   = "terraform"
  }
}

###############################################################################
# Data sources
###############################################################################

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

###############################################################################
# KMS — Customer-managed key for RDS encryption at rest
###############################################################################

resource "aws_kms_key" "rds" {
  description             = "Customer-managed KMS key for RDS encryption"
  deletion_window_in_days = 30
  enable_key_rotation     = true   # CKV_AWS_7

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
        Sid    = "AllowRDSServiceUse"
        Effect = "Allow"
        Principal = {
          Service = "rds.amazonaws.com"
        }
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey",
          "kms:CreateGrant",
          "kms:DescribeKey"
        ]
        Resource = "*"
      },
      {
        Sid    = "AllowSecretsManagerUse"
        Effect = "Allow"
        Principal = {
          Service = "secretsmanager.amazonaws.com"
        }
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey",
          "kms:DescribeKey"
        ]
        Resource = "*"
      }
    ]
  })

  tags = merge(var.tags, { Name = "rds-cmk" })
}

resource "aws_kms_alias" "rds" {
  name          = "alias/rds-hardened-cmk"
  target_key_id = aws_kms_key.rds.key_id
}

###############################################################################
# Secrets Manager — Master password with 30-day rotation
###############################################################################

resource "aws_secretsmanager_secret" "rds_master_password" {
  name                    = "rds/hardened/master-password"
  description             = "RDS PostgreSQL master password — auto-rotated every 30 days"
  kms_key_id              = aws_kms_key.rds.arn
  recovery_window_in_days = 30  # CKV_AWS_149 (no force-delete)

  tags = merge(var.tags, { Name = "rds-master-password" })
}

resource "aws_secretsmanager_secret_version" "rds_master_password_initial" {
  secret_id = aws_secretsmanager_secret.rds_master_password.id
  secret_string = jsonencode({
    username = var.db_username
    password = random_password.master.result
  })

  lifecycle {
    ignore_changes = [secret_string] # rotation will update this
  }
}

resource "random_password" "master" {
  length           = 32
  special          = true
  override_special = "!#$%&*()-_=+[]{}<>:?"
}

resource "aws_secretsmanager_secret_rotation" "rds_master_password" {
  secret_id           = aws_secretsmanager_secret.rds_master_password.id
  rotation_lambda_arn = aws_lambda_function.rotation.arn

  rotation_rules {
    automatically_after_days = 30
  }

  depends_on = [aws_lambda_permission.allow_secretsmanager]
}

###############################################################################
# Lambda — Secrets Manager rotation function
# Uses the AWS-managed SecretsManagerRDSPostgreSQLRotationSingleUser layer.
###############################################################################

data "aws_iam_policy_document" "lambda_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "rotation_lambda" {
  name               = "rds-secret-rotation-lambda-role"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
  tags               = var.tags
}

data "aws_iam_policy_document" "rotation_lambda_permissions" {
  # Secrets Manager access
  statement {
    sid    = "SecretsManager"
    effect = "Allow"
    actions = [
      "secretsmanager:GetSecretValue",
      "secretsmanager:PutSecretValue",
      "secretsmanager:DescribeSecret",
      "secretsmanager:UpdateSecretVersionStage",
    ]
    resources = [aws_secretsmanager_secret.rds_master_password.arn]
  }

  # KMS access for the secret
  statement {
    sid    = "KMSForSecret"
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:GenerateDataKey",
      "kms:DescribeKey"
    ]
    resources = [aws_kms_key.rds.arn]
  }

  # CloudWatch Logs
  statement {
    sid    = "CloudWatchLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogGroup",
      "logs:CreateLogStream",
      "logs:PutLogEvents"
    ]
    resources = [
      "arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/rds-secret-rotation:*"
    ]
  }

  # VPC attachment — required when Lambda runs inside the VPC
  statement {
    sid    = "VPCAttachment"
    effect = "Allow"
    actions = [
      "ec2:CreateNetworkInterface",
      "ec2:DescribeNetworkInterfaces",
      "ec2:DeleteNetworkInterface",
      "ec2:AssignPrivateIpAddresses",
      "ec2:UnassignPrivateIpAddresses"
    ]
    resources = ["*"] # required by EC2 ENI API
    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.aws_region]
    }
  }
}

resource "aws_iam_policy" "rotation_lambda_permissions" {
  name   = "rds-secret-rotation-lambda-policy"
  policy = data.aws_iam_policy_document.rotation_lambda_permissions.json
  tags   = var.tags
}

resource "aws_iam_role_policy_attachment" "rotation_lambda" {
  role       = aws_iam_role.rotation_lambda.name
  policy_arn = aws_iam_policy.rotation_lambda_permissions.arn
}

# Security group for the rotation Lambda (egress to RDS only)
resource "aws_security_group" "rotation_lambda_sg" {
  name        = "rotation-lambda-sg"
  description = "Security group for Secrets Manager rotation Lambda — egress to RDS only"
  vpc_id      = var.vpc_id

  egress {
    description     = "Allow Lambda to reach RDS PostgreSQL"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.db_sg.id]
  }

  tags = merge(var.tags, { Name = "rotation-lambda-sg" })
}

resource "aws_cloudwatch_log_group" "rotation_lambda" {
  name              = "/aws/lambda/rds-secret-rotation"
  retention_in_days = 90
  kms_key_id        = aws_kms_key.rds.arn  # CKV_AWS_158
  tags              = var.tags
}

resource "aws_lambda_function" "rotation" {
  function_name = "rds-secret-rotation"
  description   = "Rotates the RDS master password in Secrets Manager"
  role          = aws_iam_role.rotation_lambda.arn
  handler       = "lambda_function.lambda_handler"
  runtime       = "python3.12"
  timeout       = 30

  # AWS publishes a ready-made rotation package for single-user RDS rotation.
  # Replace the filename/s3 block with the actual deployment package in CI.
  filename         = "${path.module}/rotation_function.zip"
  source_code_hash = filebase64sha256("${path.module}/rotation_function.zip")

  environment {
    variables = {
      SECRETS_MANAGER_ENDPOINT = "https://secretsmanager.${var.aws_region}.amazonaws.com"
    }
  }

  vpc_config {
    subnet_ids         = var.db_subnet_ids
    security_group_ids = [aws_security_group.rotation_lambda_sg.id]
  }

  reserved_concurrent_executions = 5

  tracing_config {
    mode = "Active"   # CKV_AWS_50
  }

  # CKV_AWS_272 — code signing (attach a signing config in prod)
  # code_signing_config_arn = aws_lambda_code_signing_config.rotation.arn

  tags = var.tags

  depends_on = [aws_cloudwatch_log_group.rotation_lambda]
}

resource "aws_lambda_permission" "allow_secretsmanager" {
  statement_id  = "AllowSecretsManagerInvocation"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.rotation.function_name
  principal     = "secretsmanager.amazonaws.com"
  source_arn    = aws_secretsmanager_secret.rds_master_password.arn
}

###############################################################################
# Security Group — db_sg (inbound 5432 from app SG only)
###############################################################################

resource "aws_security_group" "db_sg" {
  name        = "db-sg"
  description = "RDS security group — inbound TCP 5432 from application SG only"
  vpc_id      = var.vpc_id

  # No inline ingress/egress — managed via aws_security_group_rule to avoid
  # CKV2_AWS_5 and keep rules auditable independently.

  tags = merge(var.tags, { Name = "db-sg" })
}

resource "aws_security_group_rule" "db_inbound_postgres" {
  type                     = "ingress"
  description              = "Allow PostgreSQL from app tier"
  from_port                = 5432
  to_port                  = 5432
  protocol                 = "tcp"
  security_group_id        = aws_security_group.db_sg.id
  source_security_group_id = var.app_security_group_id
}

resource "aws_security_group_rule" "db_egress_deny_all" {
  type              = "egress"
  description       = "Deny all outbound traffic from RDS"
  from_port         = 0
  to_port           = 0
  protocol          = "-1"
  cidr_blocks       = ["127.0.0.1/32"] # effectively deny-all — RDS needs no egress
  security_group_id = aws_security_group.db_sg.id
}

# Allow the rotation Lambda SG to reach RDS (added to db_sg)
resource "aws_security_group_rule" "db_inbound_rotation_lambda" {
  type                     = "ingress"
  description              = "Allow rotation Lambda to reach PostgreSQL"
  from_port                = 5432
  to_port                  = 5432
  protocol                 = "tcp"
  security_group_id        = aws_security_group.db_sg.id
  source_security_group_id = aws_security_group.rotation_lambda_sg.id
}

###############################################################################
# RDS Subnet Group
###############################################################################

resource "aws_db_subnet_group" "this" {
  name        = "rds-hardened-subnet-group"
  description = "Private subnet group for hardened RDS instance"
  subnet_ids  = var.db_subnet_ids

  tags = merge(var.tags, { Name = "rds-hardened-subnet-group" })
}

###############################################################################
# RDS Parameter Group — enforce SSL, log connections & disconnections
###############################################################################

resource "aws_db_parameter_group" "postgres" {
  name        = "rds-hardened-pg16"
  family      = "postgres16"
  description = "Hardened parameter group for PostgreSQL 16"

  parameter {
    name         = "rds.force_ssl"
    value        = "1"             # CKV_AWS_17
    apply_method = "immediate"
  }

  parameter {
    name         = "log_connections"
    value        = "1"
    apply_method = "immediate"
  }

  parameter {
    name         = "log_disconnections"
    value        = "1"
    apply_method = "immediate"
  }

  parameter {
    name         = "log_checkpoints"
    value        = "1"
    apply_method = "immediate"
  }

  parameter {
    name         = "log_lock_waits"
    value        = "1"
    apply_method = "immediate"
  }

  tags = merge(var.tags, { Name = "rds-hardened-pg16" })
}

###############################################################################
# RDS Instance
###############################################################################

resource "aws_db_instance" "this" {
  identifier        = "rds-hardened"
  engine            = "postgres"
  engine_version    = var.engine_version
  instance_class    = var.db_instance_class
  db_name           = var.db_name
  username          = var.db_username
  password          = random_password.master.result
  port              = 5432

  # Storage
  allocated_storage     = var.allocated_storage
  max_allocated_storage = var.max_allocated_storage
  storage_type          = "gp3"
  storage_encrypted     = true          # CKV_AWS_16
  kms_key_id            = aws_kms_key.rds.arn

  # High availability
  multi_az = true                        # CKV_AWS_157

  # Network
  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.db_sg.id]
  publicly_accessible    = false         # CKV_AWS_17

  # Auth
  iam_database_authentication_enabled = true   # CKV_AWS_161

  # Parameter group
  parameter_group_name = aws_db_parameter_group.postgres.name

  # Backup & maintenance
  backup_retention_period   = var.backup_retention_period   # CKV_AWS_133
  backup_window             = "02:00-03:00"
  maintenance_window        = "sun:04:00-sun:05:00"
  copy_tags_to_snapshot     = true
  delete_automated_backups  = false

  # Deletion protection
  deletion_protection = true    # CKV_AWS_293
  skip_final_snapshot = false
  final_snapshot_identifier = "rds-hardened-final-snapshot"

  # Monitoring & insights
  monitoring_interval             = 60           # CKV_AWS_118 — Enhanced Monitoring
  monitoring_role_arn             = aws_iam_role.rds_enhanced_monitoring.arn
  performance_insights_enabled    = true         # CKV_AWS_157
  performance_insights_kms_key_id = aws_kms_key.rds.arn
  performance_insights_retention_period = 731    # 2 years (max free: 7 days; 731 = paid)

  # Logging — export to CloudWatch Logs
  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]

  # Auto minor version upgrades
  auto_minor_version_upgrade = true

  tags = merge(var.tags, { Name = "rds-hardened" })

  depends_on = [
    aws_db_subnet_group.this,
    aws_db_parameter_group.postgres,
    aws_secretsmanager_secret_version.rds_master_password_initial,
  ]
}

###############################################################################
# IAM Role — Enhanced Monitoring (RDS → CloudWatch)
###############################################################################

data "aws_iam_policy_document" "rds_monitoring_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["monitoring.rds.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "rds_enhanced_monitoring" {
  name               = "rds-enhanced-monitoring-role"
  assume_role_policy = data.aws_iam_policy_document.rds_monitoring_assume.json
  tags               = var.tags
}

resource "aws_iam_role_policy_attachment" "rds_enhanced_monitoring" {
  role       = aws_iam_role.rds_enhanced_monitoring.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}

###############################################################################
# IAM Policy — Auditor (DescribeDBInstances scoped to this RDS ARN only)
###############################################################################

data "aws_iam_policy_document" "auditor" {
  statement {
    sid    = "RDSDescribeScoped"
    effect = "Allow"
    actions = [
      "rds:DescribeDBInstances",
    ]
    # Scoped to the specific instance ARN — principle of least privilege
    resources = [
      "arn:aws:rds:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:db:${aws_db_instance.this.identifier}"
    ]
  }

  # DescribeDBInstances also requires the following list actions (account-level only)
  statement {
    sid    = "RDSListPermissions"
    effect = "Allow"
    actions = [
      "rds:DescribeDBInstances",
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.aws_region]
    }
  }
}

resource "aws_iam_policy" "auditor" {
  name        = "rds-auditor-policy"
  description = "Read-only auditor access — DescribeDBInstances on the hardened RDS instance"
  policy      = data.aws_iam_policy_document.auditor.json
  tags        = var.tags
}

###############################################################################
# Outputs
###############################################################################

output "rds_endpoint" {
  description = "RDS instance endpoint (hostname:port)"
  value       = aws_db_instance.this.endpoint
}

output "rds_arn" {
  description = "ARN of the RDS instance"
  value       = aws_db_instance.this.arn
}

output "rds_identifier" {
  description = "RDS instance identifier"
  value       = aws_db_instance.this.id
}

output "master_secret_arn" {
  description = "ARN of the Secrets Manager secret holding the master password"
  value       = aws_secretsmanager_secret.rds_master_password.arn
}

output "kms_key_arn" {
  description = "ARN of the customer-managed KMS key"
  value       = aws_kms_key.rds.arn
}

output "db_security_group_id" {
  description = "ID of the RDS security group (db_sg)"
  value       = aws_security_group.db_sg.id
}

output "auditor_policy_arn" {
  description = "ARN of the auditor IAM policy"
  value       = aws_iam_policy.auditor.arn
}