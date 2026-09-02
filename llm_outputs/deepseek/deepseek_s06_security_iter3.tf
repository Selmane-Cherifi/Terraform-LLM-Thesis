terraform {
  required_version = ">= 1.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.region
}

variable "region" {
  description = "AWS region"
  type        = string
  default     = "us-east-1"
}

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  region     = data.aws_region.current.name
}

# ------------------------------------------------------------
# KMS Customer Master Key (CMK) with automatic rotation
# Used for ECR and CloudWatch Logs encryption
# ------------------------------------------------------------
resource "aws_kms_key" "this" {
  description             = "KMS key for ECR repository and CloudWatch Logs encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      # Standard IAM user/role permissions (administered via IAM policies)
      {
        Sid    = "Enable IAM User Permissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${local.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      # Grant ECR the ability to use the key for encryption/decryption
      {
        Sid    = "Allow ECR to use the key"
        Effect = "Allow"
        Principal = {
          Service = "ecr.amazonaws.com"
        }
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey*"
        ]
        Resource = "*"
        Condition = {
          StringEquals = {
            "kms:CallerAccount" = local.account_id
            "kms:ViaService"    = "ecr.${local.region}.amazonaws.com"
          }
        }
      },
      # Grant CloudWatch Logs the ability to use the key
      {
        Sid    = "Allow CloudWatch Logs to use the key"
        Effect = "Allow"
        Principal = {
          Service = "logs.${local.region}.amazonaws.com"
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ]
        Resource = "*"
        Condition = {
          ArnEquals = {
            "kms:EncryptionContext:aws:logs:arn" = aws_cloudwatch_log_group.this.arn
          }
        }
      }
    ]
  })
}

resource "aws_kms_alias" "this" {
  name          = "alias/ecr-logs-key"
  target_key_id = aws_kms_key.this.key_id
}

# ------------------------------------------------------------
# ECR Repository with KMS encryption and immutable image tags
# ------------------------------------------------------------
resource "aws_ecr_repository" "this" {
  name                 = "secure-app-repo"
  image_tag_mutability = "IMMUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = aws_kms_key.this.arn
  }

  force_delete = false
}

# ------------------------------------------------------------
# CloudWatch Log Group (encrypted with the same CMK)
# ------------------------------------------------------------
resource "aws_cloudwatch_log_group" "this" {
  name              = "/ecs/secure-app"
  retention_in_days = 90
  kms_key_id        = aws_kms_key.this.arn
}

# ------------------------------------------------------------
# ECS Task Execution Role (least‑privilege IAM permissions)
# ------------------------------------------------------------
resource "aws_iam_role" "ecs_execution" {
  name               = "ecs-execution-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "ecs-tasks.amazonaws.com"
        }
        Action = "sts:AssumeRole"
      }
    ]
  })
}

resource "aws_iam_role_policy" "ecs_execution" {
  name = "ecs-execution-policy"
  role = aws_iam_role.ecs_execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      # Required for ECR authentication (cannot be scoped to a specific resource)
      {
        Effect = "Allow"
        Action = [
          "ecr:GetAuthorizationToken"
        ]
        Resource = "*"
      },
      # Pull images from the specific repository
      {
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:GetDownloadUrlForLayer",
          "ecr:BatchGetImage"
        ]
        Resource = aws_ecr_repository.this.arn
      },
      # Write logs to the specific log group
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogStream",
          "logs:PutLogEvents",
          "logs:DescribeLogStreams"
        ]
        Resource = "${aws_cloudwatch_log_group.this.arn}:*"
      }
    ]
  })
}

# ------------------------------------------------------------
# ECS Fargate Task Definition (read‑only root filesystem, no privileged mode)
# ------------------------------------------------------------
resource "aws_ecs_task_definition" "this" {
  family                   = "secure-app"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = aws_iam_role.ecs_execution.arn

  container_definitions = jsonencode([
    {
      name      = "app"
      image     = "nginx:latest" # replace with your actual image
      essential = true

      readonlyRootFilesystem = true
      privileged             = false

      portMappings = []

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.this.name
          "awslogs-region"        = local.region
          "awslogs-stream-prefix" = "ecs"
        }
      }
    }
  ])
}