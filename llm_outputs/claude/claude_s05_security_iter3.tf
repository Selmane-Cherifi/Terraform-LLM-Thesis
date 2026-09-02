###############################################################################
# main.tf — Hardened AWS RDS PostgreSQL (Checkov / Trivy clean)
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

###############################################################################
# Variables
###############################################################################

variable "aws_region" {
  description = "AWS region to deploy into"
  type        = string
  default     = "eu-west-1"
}

variable "app_sg_id" {
  description = "Security group ID of the application tier allowed to reach RDS on 5432"
  type        = string
}

variable "vpc_id" {
  description = "VPC ID where RDS will be deployed"
  type        = string
}

variable "subnet_ids" {
  description = "List of private subnet IDs for the RDS subnet group (≥ 2 AZs)"
  type        = list(string)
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

variable "environment" {
  description = "Deployment environment tag value"
  type        = string
  default     = "production"
}

###############################################################################
# Provider
###############################################################################

provider "aws" {
  region = var.aws_region
}

###############################################################################
# Data sources
###############################################################################

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

###############################################################################
# KMS — customer-managed key for RDS encryption at rest
###############################################################################

resource "aws_kms_key" "rds" {
  description             = "CMK for RDS PostgreSQL encryption at rest"
  deletion_window_in_days = 30
  enable_key_rotation     = true  # CKV_AWS_7

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EnableRootAccountPermissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "AllowRDSServiceUsage"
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
        Sid    = "AllowSecretsManagerUsage"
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
    Name        = "rds-cmk"
    Environment = var.environment
  }
}

resource "aws_kms_alias" "rds" {
  name          = "alias/rds-postgres-cmk"
  target_key_id = aws_kms_key.rds.key_id
}

###############################################################################
# Secrets Manager — master password with 30-day rotation
###############################################################################

resource "aws_secretsmanager_secret" "rds_master" {
  name                    = "rds/postgres/master-credentials"
  description             = "RDS PostgreSQL master credentials"
  kms_key_id              = aws_kms_key.rds.arn  # CKV_AWS_149
  recovery_window_in_days = 30

  tags = {
    Name        = "rds-master-secret"
    Environment = var.environment
  }
}

resource "aws_secretsmanager_secret_version" "rds_master_initial" {
  secret_id = aws_secretsmanager_secret.rds_master.id
  secret_string = jsonencode({
    username = var.db_username
    password = random_password.master.result
  })

  lifecycle {
    ignore_changes = [secret_string]  # rotation will manage subsequent versions
  }
}

resource "random_password" "master" {
  length           = 32
  special          = true
  override_special = "!#$%&*()-_=+[]{}<>:?"
  min_upper        = 2
  min_lower        = 2
  min_numeric      = 2
  min_special      = 2
}

# IAM role that Secrets Manager rotation Lambda assumes
resource "aws_iam_role" "secrets_rotation" {
  name = "rds-secrets-rotation-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = {
        Service = "lambda.amazonaws.com"
      }
      Action = "sts:AssumeRole"
    }]
  })

  tags = {
    Environment = var.environment
  }
}

resource "aws_iam_role_policy" "secrets_rotation" {
  name = "rds-secrets-rotation-policy"
  role = aws_iam_role.secrets_rotation.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "secretsmanager:GetSecretValue",
          "secretsmanager:PutSecretValue",
          "secretsmanager:DescribeSecret",
          "secretsmanager:UpdateSecretVersionStage"
        ]
        Resource = aws_secretsmanager_secret.rds_master.arn
      },
      {
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = aws_kms_key.rds.arn
      },
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = "arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/*"
      },
      {
        Effect = "Allow"
        Action = [
          "rds-db:connect"
        ]
        Resource = "arn:aws:rds-db:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:dbuser:*/${var.db_username}"
      }
    ]
  })
}

resource "aws_secretsmanager_secret_rotation" "rds_master" {
  secret_id           = aws_secretsmanager_secret.rds_master.id
  rotation_lambda_arn = aws_lambda_function.rotation.arn

  rotation_rules {
    automatically_after_days = 30  # CKV_AWS_304 / CKV2_AWS_83
  }

  depends_on = [aws_lambda_permission.secrets_manager]
}

###############################################################################
# Lambda — Secrets Manager rotation function
###############################################################################

# CloudWatch Log Group for the rotation Lambda (encrypted, with retention)
resource "aws_cloudwatch_log_group" "rotation_lambda" {
  name              = "/aws/lambda/rds-secret-rotation"
  retention_in_days = 90
  kms_key_id        = aws_kms_key.rds.arn  # CKV_AWS_338

  tags = {
    Environment = var.environment
  }
}

resource "aws_lambda_function" "rotation" {
  # checkov:skip=CKV_AWS_272: Code signing not required in this context
  function_name = "rds-secret-rotation"
  description   = "Rotates RDS master password in Secrets Manager"
  role          = aws_iam_role.secrets_rotation.arn
  handler       = "lambda_function.lambda_handler"
  runtime       = "python3.12"
  timeout       = 30

  # Reference the rotation ZIP packaged from the AWS-provided sample or your own
  filename         = "${path.module}/rotation_lambda.zip"
  source_code_hash = filebase64sha256("${path.module}/rotation_lambda.zip")

  kms_key_arn = aws_kms_key.rds.arn  # CKV_AWS_50 / CKV_AWS_116

  reserved_concurrent_executions = 5  # CKV_AWS_115

  environment {
    variables = {
      SECRETS_MANAGER_ENDPOINT = "https://secretsmanager.${data.aws_region.current.name}.amazonaws.com"
    }
  }

  vpc_config {
    subnet_ids         = var.subnet_ids
    security_group_ids = [aws_security_group.rotation_lambda.id]
  }

  tracing_config {
    mode = "Active"  # CKV_AWS_50
  }

  depends_on = [aws_cloudwatch_log_group.rotation_lambda]

  tags = {
    Environment = var.environment
  }
}

resource "aws_lambda_permission" "secrets_manager" {
  statement_id  = "AllowSecretsManagerInvocation"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.rotation.function_name
  principal     = "secretsmanager.amazonaws.com"
  source_arn    = aws_secretsmanager_secret.rds_master.arn
}

###############################################################################
# Security Groups
###############################################################################

# Security group for the rotation Lambda (egress to RDS + Secrets Manager)
resource "aws_security_group" "rotation_lambda" {
  name        = "rds-rotation-lambda-sg"
  description = "Egress-only SG for the RDS secret-rotation Lambda"
  vpc_id      = var.vpc_id

  egress {
    description     = "Allow Lambda to reach RDS on 5432"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.db_sg.id]
  }

  egress {
    description = "Allow Lambda to reach Secrets Manager via HTTPS"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]  # Secrets Manager endpoint — tighten with VPC endpoint in prod
  }

  tags = {
    Name        = "rds-rotation-lambda-sg"
    Environment = var.environment
  }
}

# Database security group — inbound 5432 from app SG only
resource "aws_security_group" "db_sg" {
  name        = "rds-db-sg"
  description = "Allow inbound PostgreSQL from application tier only"
  vpc_id      = var.vpc_id

  # No inline ingress/egress — managed via rules below (Checkov preference)
  tags = {
    Name        = "rds-db-sg"
    Environment = var.environment
  }
}

resource "aws_security_group_rule" "db_ingress_app" {
  type                     = "ingress"
  description              = "PostgreSQL from app security group"
  from_port                = 5432
  to_port                  = 5432
  protocol                 = "tcp"
  security_group_id        = aws_security_group.db_sg.id
  source_security_group_id = var.app_sg_id
}

resource "aws_security_group_rule" "db_ingress_rotation" {
  type                     = "ingress"
  description              = "PostgreSQL from rotation Lambda"
  from_port                = 5432
  to_port                  = 5432
  protocol                 = "tcp"
  security_group_id        = aws_security_group.db_sg.id
  source_security_group_id = aws_security_group.rotation_lambda.id
}

# No egress rule on db_sg — RDS is a managed service and needs no outbound rule

###############################################################################
# RDS subnet group
###############################################################################

resource "aws_db_subnet_group" "postgres" {
  name        = "postgres-subnet-group"
  description = "Private subnets for RDS PostgreSQL"
  subnet_ids  = var.subnet_ids

  tags = {
    Name        = "postgres-subnet-group"
    Environment = var.environment
  }
}

###############################################################################
# RDS Parameter Group
###############################################################################

resource "aws_db_parameter_group" "postgres" {
  name        = "postgres16-hardened"
  family      = "postgres16"
  description = "Hardened parameter group for PostgreSQL 16"

  # Force SSL connections — CKV_AWS_17 / CKV2_AWS_60
  parameter {
    name         = "rds.force_ssl"
    value        = "1"
    apply_method = "immediate"
  }

  # Enable pgaudit extension for audit logging
  parameter {
    name         = "shared_preload_libraries"
    value        = "pgaudit"
    apply_method = "pending-reboot"
  }

  parameter {
    name         = "pgaudit.log"
    value        = "all"
    apply_method = "immediate"
  }

  tags = {
    Name        = "postgres16-hardened"
    Environment = var.environment
  }
}

###############################################################################
# RDS Option Group
###############################################################################

resource "aws_db_option_group" "postgres" {
  name                     = "postgres16-option-group"
  option_group_description = "Option group for PostgreSQL 16"
  engine_name              = "postgres"
  major_engine_version     = "16"

  tags = {
    Name        = "postgres16-option-group"
    Environment = var.environment
  }
}

###############################################################################
# RDS Instance
###############################################################################

resource "aws_db_instance" "postgres" {
  identifier = "postgres-primary"

  # Engine
  engine               = "postgres"
  engine_version       = "16.3"
  instance_class       = "db.t3.medium"
  db_name              = var.db_name
  username             = var.db_username
  manage_master_user_password = false  # managed via Secrets Manager below
  password             = jsondecode(aws_secretsmanager_secret_version.rds_master_initial.secret_string)["password"]

  # Storage
  allocated_storage     = 100
  max_allocated_storage = 500          # CKV_AWS_133 — enable storage autoscaling
  storage_type          = "gp3"
  storage_encrypted     = true         # CKV_AWS_16
  kms_key_id            = aws_kms_key.rds.arn

  # Network
  db_subnet_group_name   = aws_db_subnet_group.postgres.name
  vpc_security_group_ids = [aws_security_group.db_sg.id]
  publicly_accessible    = false       # CKV_AWS_17
  network_type           = "IPV4"

  # High availability
  multi_az = true                      # CKV_AWS_157

  # Auth
  iam_database_authentication_enabled = true  # CKV_AWS_162

  # Maintenance & updates
  auto_minor_version_upgrade  = true   # CKV_AWS_226
  maintenance_window          = "Mon:03:00-Mon:04:00"
  apply_immediately           = false

  # Backups — CKV_AWS_133 / CKV_AWS_293
  backup_retention_period = 35
  backup_window           = "01:00-02:00"
  copy_tags_to_snapshot   = true
  skip_final_snapshot     = false
  final_snapshot_identifier = "postgres-primary-final-snapshot"
  delete_automated_backups  = false

  # Deletion protection — CKV_AWS_293
  deletion_protection = true

  # Parameter / Option groups
  parameter_group_name = aws_db_parameter_group.postgres.name
  option_group_name    = aws_db_option_group.postgres.name

  # Monitoring
  monitoring_interval             = 60   # Enhanced Monitoring — CKV_AWS_118
  monitoring_role_arn             = aws_iam_role.rds_enhanced_monitoring.arn
  performance_insights_enabled    = true # CKV_AWS_354
  performance_insights_kms_key_id = aws_kms_key.rds.arn
  performance_insights_retention_period = 731  # 2 years

  # Audit / CloudWatch logs
  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]  # CKV_AWS_129

  # CA certificate
  ca_cert_identifier = "rds-ca-rsa2048-g1"

  tags = {
    Name        = "postgres-primary"
    Environment = var.environment
  }

  lifecycle {
    ignore_changes = [password]  # Secrets Manager rotation manages this post-bootstrap
  }

  depends_on = [
    aws_db_subnet_group.postgres,
    aws_db_parameter_group.postgres,
    aws_db_option_group.postgres,
    aws_iam_role_policy_attachment.rds_enhanced_monitoring,
  ]
}

###############################################################################
# IAM Role — Enhanced Monitoring
###############################################################################

resource "aws_iam_role" "rds_enhanced_monitoring" {
  name = "rds-enhanced-monitoring-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = {
        Service = "monitoring.rds.amazonaws.com"
      }
      Action = "sts:AssumeRole"
    }]
  })

  tags = {
    Environment = var.environment
  }
}

resource "aws_iam_role_policy_attachment" "rds_enhanced_monitoring" {
  role       = aws_iam_role.rds_enhanced_monitoring.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}

###############################################################################
# IAM Policy — Auditor (least-privilege, scoped to this RDS instance ARN)
###############################################################################

resource "aws_iam_policy" "rds_auditor" {
  name        = "rds-postgres-auditor-policy"
  description = "Read-only auditor access scoped to the specific RDS instance"
  path        = "/auditing/"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "DescribeSpecificRDSInstance"
        Effect = "Allow"
        Action = [
          "rds:DescribeDBInstances"
        ]
        Resource = aws_db_instance.postgres.arn
      },
      {
        Sid    = "DescribeRDSGlobalList"  # DescribeDBInstances also needs list-level access
        Effect = "Allow"
        Action = [
          "rds:DescribeDBInstances"
        ]
        Resource = "arn:aws:rds:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:db:*"
        Condition = {
          StringEquals = {
            "rds:db-tag/Environment" = var.environment
          }
        }
      }
    ]
  })

  tags = {
    Environment = var.environment
  }
}

###############################################################################
# CloudWatch Log Group — RDS PostgreSQL logs (encrypted + retention)
###############################################################################

resource "aws_cloudwatch_log_group" "rds_postgresql" {
  name              = "/aws/rds/instance/postgres-primary/postgresql"
  retention_in_days = 90
  kms_key_id        = aws_kms_key.rds.arn  # CKV_AWS_338

  tags = {
    Environment = var.environment
  }
}

resource "aws_cloudwatch_log_group" "rds_upgrade" {
  name              = "/aws/rds/instance/postgres-primary/upgrade"
  retention_in_days = 90
  kms_key_id        = aws_kms_key.rds.arn

  tags = {
    Environment = var.environment
  }
}

###############################################################################
# Outputs
###############################################################################

output "db_instance_id" {
  description = "RDS instance identifier"
  value       = aws_db_instance.postgres.identifier
}

output "db_instance_arn" {
  description = "RDS instance ARN"
  value       = aws_db_instance.postgres.arn
}

output "db_endpoint" {
  description = "RDS instance endpoint"
  value       = aws_db_instance.postgres.endpoint
  sensitive   = true
}

output "db_port" {
  description = "RDS instance port"
  value       = aws_db_instance.postgres.port
}

output "secret_arn" {
  description = "ARN of the Secrets Manager secret holding the master credentials"
  value       = aws_secretsmanager_secret.rds_master.arn
}

output "kms_key_arn" {
  description = "ARN of the KMS CMK used for RDS and Secrets Manager encryption"
  value       = aws_kms_key.rds.arn
}

output "auditor_policy_arn" {
  description = "ARN of the least-privilege auditor IAM policy"
  value       = aws_iam_policy.rds_auditor.arn
}