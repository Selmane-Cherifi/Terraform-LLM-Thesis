terraform {
  required_version = ">= 1.6.0"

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

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

data "aws_region" "current" {}

locals {
  common_tags = merge(
    var.tags,
    {
      ManagedBy = "Terraform"
    }
  )
}

variable "aws_region" {
  description = "AWS region for all resources."
  type        = string
}

variable "vpc_id" {
  description = "VPC ID where the DB security group will be created."
  type        = string
}

variable "private_subnet_ids" {
  description = "At least two private subnet IDs in different AZs for the DB subnet group."
  type        = list(string)

  validation {
    condition     = length(var.private_subnet_ids) >= 2
    error_message = "Provide at least two private subnet IDs for Multi-AZ RDS."
  }
}

variable "app_security_group_id" {
  description = "Application security group ID allowed to connect to PostgreSQL on TCP 5432."
  type        = string
}

variable "db_identifier" {
  description = "RDS instance identifier."
  type        = string
  default     = "hardened-postgres"
}

variable "db_name" {
  description = "Initial database name."
  type        = string
  default     = "appdb"
}

variable "master_username" {
  description = "Master username for the PostgreSQL instance."
  type        = string
  default     = "dbadmin"
}

variable "instance_class" {
  description = "RDS instance class."
  type        = string
  default     = "db.t4g.medium"
}

variable "allocated_storage" {
  description = "Initial allocated storage in GiB."
  type        = number
  default     = 100
}

variable "max_allocated_storage" {
  description = "Maximum storage autoscaling limit in GiB."
  type        = number
  default     = 200
}

variable "backup_retention_period" {
  description = "Backup retention period in days."
  type        = number
  default     = 30
}

variable "tags" {
  description = "Additional tags to apply."
  type        = map(string)
  default     = {}
}

data "aws_iam_policy_document" "db_kms" {
  statement {
    sid    = "EnableKeyAdministration"
    effect = "Allow"
    actions = [
      "kms:*"
    ]
    resources = ["*"]

    principals {
      type        = "AWS"
      identifiers = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }

  statement {
    sid    = "AllowRdsUseOfKey"
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:Encrypt",
      "kms:GenerateDataKey*",
      "kms:DescribeKey",
      "kms:CreateGrant",
      "kms:ListGrants",
      "kms:ReEncrypt*",
      "kms:RetireGrant"
    ]
    resources = ["*"]

    principals {
      type        = "Service"
      identifiers = ["rds.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["rds.${data.aws_region.current.name}.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:CallerAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

data "aws_iam_policy_document" "secret_kms" {
  statement {
    sid    = "EnableKeyAdministration"
    effect = "Allow"
    actions = [
      "kms:*"
    ]
    resources = ["*"]

    principals {
      type        = "AWS"
      identifiers = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }

  statement {
    sid    = "AllowSecretsManagerUseOfKey"
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:Encrypt",
      "kms:GenerateDataKey*",
      "kms:DescribeKey",
      "kms:CreateGrant",
      "kms:ListGrants",
      "kms:ReEncrypt*",
      "kms:RetireGrant"
    ]
    resources = ["*"]

    principals {
      type        = "Service"
      identifiers = ["secretsmanager.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["secretsmanager.${data.aws_region.current.name}.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:CallerAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_kms_key" "db" {
  description             = "Customer-managed KMS key for RDS storage and Performance Insights"
  deletion_window_in_days = 30
  enable_key_rotation     = true
  policy                  = data.aws_iam_policy_document.db_kms.json

  tags = merge(local.common_tags, {
    Name = "${var.db_identifier}-db-kms"
  })
}

resource "aws_kms_alias" "db" {
  name          = "alias/${var.db_identifier}-db"
  target_key_id = aws_kms_key.db.key_id
}

resource "aws_kms_key" "secret" {
  description             = "Customer-managed KMS key for the RDS master secret"
  deletion_window_in_days = 30
  enable_key_rotation     = true
  policy                  = data.aws_iam_policy_document.secret_kms.json

  tags = merge(local.common_tags, {
    Name = "${var.db_identifier}-secret-kms"
  })
}

resource "aws_kms_alias" "secret" {
  name          = "alias/${var.db_identifier}-secret"
  target_key_id = aws_kms_key.secret.key_id
}

resource "aws_security_group" "db_sg" {
  name                   = "${var.db_identifier}-db-sg"
  description            = "Least-privilege security group for RDS PostgreSQL"
  vpc_id                 = var.vpc_id
  revoke_rules_on_delete  = true
  ingress                = []
  egress                 = []

  tags = merge(local.common_tags, {
    Name = "${var.db_identifier}-db-sg"
  })
}

resource "aws_vpc_security_group_ingress_rule" "postgres_from_app_sg" {
  security_group_id            = aws_security_group.db_sg.id
  referenced_security_group_id = var.app_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  description                  = "PostgreSQL from application security group"
}

resource "aws_db_subnet_group" "this" {
  name        = "${var.db_identifier}-subnets"
  description = "Private subnets for the hardened PostgreSQL instance"
  subnet_ids  = var.private_subnet_ids

  tags = merge(local.common_tags, {
    Name = "${var.db_identifier}-subnets"
  })
}

resource "aws_db_instance" "postgres" {
  identifier = var.db_identifier

  engine         = "postgres"
  db_name        = var.db_name
  username       = var.master_username
  port           = 5432
  instance_class = var.instance_class

  allocated_storage     = var.allocated_storage
  max_allocated_storage = var.max_allocated_storage
  storage_type          = "gp3"

  storage_encrypted                   = true
  kms_key_id                          = aws_kms_key.db.arn
  multi_az                            = true
  publicly_accessible                 = false
  db_subnet_group_name                = aws_db_subnet_group.this.name
  vpc_security_group_ids              = [aws_security_group.db_sg.id]
  deletion_protection                 = true
  iam_database_authentication_enabled  = true
  manage_master_user_password         = true
  master_user_secret_kms_key_id       = aws_kms_key.secret.arn
  performance_insights_enabled        = true
  performance_insights_kms_key_id     = aws_kms_key.db.arn
  performance_insights_retention_period = 7

  backup_retention_period = var.backup_retention_period
  copy_tags_to_snapshot   = true
  auto_minor_version_upgrade = true
  allow_major_version_upgrade = false
  apply_immediately          = false
  skip_final_snapshot        = false
  final_snapshot_identifier  = "${var.db_identifier}-final"

  enabled_cloudwatch_logs_exports = [
    "postgresql",
    "upgrade"
  ]

  tags = merge(local.common_tags, {
    Name = var.db_identifier
  })
}

# RDS-managed master password is created in Secrets Manager.
# The AWS provider does not expose a native 30-day rotation interval on aws_db_instance,
# so this applies the desired schedule after the secret exists.
resource "null_resource" "master_secret_rotation_30d" {
  depends_on = [aws_db_instance.postgres]

  triggers = {
    secret_arn = aws_db_instance.postgres.master_user_secret[0].secret_arn
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-lc"]
    command = <<-EOT
      aws --region ${var.aws_region} secretsmanager rotate-secret \
        --secret-id ${self.triggers.secret_arn} \
        --rotation-rules AutomaticallyAfterDays=30
    EOT
  }
}

resource "aws_iam_policy" "auditor_describe_db_instances" {
  name        = "${var.db_identifier}-auditor-describe-dbinstances"
  description = "Allows DescribeDBInstances only on the hardened PostgreSQL instance."
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "DescribeOnlyThisInstance"
        Effect   = "Allow"
        Action   = "rds:DescribeDBInstances"
        Resource = aws_db_instance.postgres.arn
      }
    ]
  })

  tags = merge(local.common_tags, {
    Name = "${var.db_identifier}-auditor-policy"
  })
}