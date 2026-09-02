terraform {
  required_version = ">= 1.0.0"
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

variable "aws_region" {
  type        = string
  description = "The AWS region to deploy resources into"
  default     = "us-east-1"
}

variable "environment" {
  type        = string
  description = "Environment name for tagging and resource naming"
  default     = "production"
}

#-------------------------------------------------------------------------------
# Data Sources
#-------------------------------------------------------------------------------
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

#-------------------------------------------------------------------------------
# KMS Customer Managed Key (CMK)
#-------------------------------------------------------------------------------
resource "aws_kms_key" "ecs_encryption_key" {
  description             = "KMS CMK for ECR and CloudWatch log encryption"
  deletion_window_in_days = 30
  enable_key_rotation     = true # Meets Checkov CKV_AWS_7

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
        Sid    = "Allow ECR and CloudWatch to use the key"
        Effect = "Allow"
        Principal = {
          Service = [
            "ecr.amazonaws.com",
            "logs.${data.aws_region.current.name}.amazonaws.com"
          ]
        }
        Action = [
          "kms:Encrypt*",
          "kms:Decrypt*",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:Describe*"
        ]
        Resource = "*"
      }
    ]
  })

  tags = {
    Environment = var.environment
  }
}

resource "aws_kms_alias" "ecs_encryption_key_alias" {
  name          = "alias/${var.environment}-ecs-key"
  target_key_id = aws_kms_key.ecs_encryption_key.key_id
}

#-------------------------------------------------------------------------------
# ECR Repository
#-------------------------------------------------------------------------------
resource "aws_ecr_repository" "repo" {
  name                 = "${var.environment}-secure-app"
  image_tag_mutability = "IMMUTABLE" # Meets user requirement

  image_scanning_configuration {
    scan_on_push = true # Meets Checkov CKV_AWS_51 / Trivy vulnerabilities detection
  }

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = aws_kms_key.ecs_encryption_key.arn # Meets Checkov CKV_AWS_136
  }

  tags = {
    Environment = var.environment
  }
}

#-------------------------------------------------------------------------------
# CloudWatch Log Group
#-------------------------------------------------------------------------------
resource "aws_cloudwatch_log_group" "ecs_log_group" {
  name              = "/ecs/${var.environment}-secure-app"
  retention_in_days = 90                                 # Meets Checkov CKV_AWS_66
  kms_key_id        = aws_kms_key.ecs_encryption_key.arn # Meets Checkov CKV_AWS_158

  tags = {
    Environment = var.environment
  }
}

#-------------------------------------------------------------------------------
# IAM Roles & Policies (Least-Privilege)
#-------------------------------------------------------------------------------

# ECS Task Execution Role
resource "aws_iam_role" "ecs_task_execution_role" {
  name = "${var.environment}-ecs-task-execution-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "ecs-tasks.amazonaws.com"
        }
      }
    ]
  })

  tags = {
    Environment = var.environment
  }
}

# Scoped Execution Policy (No broad * permissions where possible)
resource "aws_iam_policy" "ecs_task_execution_policy" {
  name        = "${var.environment}-ecs-task-execution-policy"
  description = "Least-privilege policy for ECS Fargate task execution"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "ECRAuthToken"
        Effect = "Allow"
        # ecr:GetAuthorizationToken only supports "*" resource level from AWS
        Action   = "ecr:GetAuthorizationToken"
        Resource = "*" 
      },
      {
        Sid    = "ECRReadActions"
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:GetDownloadUrlForLayer",
          "ecr:BatchGetImage"
        ]
        Resource = [aws_ecr_repository.repo.arn] # Scoped specifically to the ECR repo
      },
      {
        Sid    = "CloudWatchLogsActions"
        Effect = "Allow"
        Action = [
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = ["${aws_cloudwatch_log_group.ecs_log_group.arn}:*"] # Scoped specifically to the log group
      },
      {
        Sid    = "KMSDecryptActions"
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = [aws_kms_key.ecs_encryption_key.arn] # Scoped specifically to the CMK
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "execution_policy_attach" {
  role       = aws_iam_role.ecs_task_execution_role.name
  policy_arn = aws_iam_policy.ecs_task_execution_policy.arn
}

# ECS Task Role (For application runtime permissions - empty by default for security)
resource "aws_iam_role" "ecs_task_role" {
  name = "${var.environment}-ecs-task-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "ecs-tasks.amazonaws.com"
        }
      }
    ]
  })

  tags = {
    Environment = var.environment
  }
}

#-------------------------------------------------------------------------------
# ECS Task Definition
#-------------------------------------------------------------------------------
resource "aws_ecs_task_definition" "task" {
  family                   = "${var.environment}-secure-task"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = aws_iam_role.ecs_task_execution_role.arn
  task_role_arn            = aws_iam_role.ecs_task_role.arn

  container_definitions = jsonencode([
    {
      name = "app"
      # Fallback scratch image if your actual image is not yet pushed to ECR
      image     = "${aws_ecr_repository.repo.repository_url}:latest"
      essential = true

      # Security Hardening Framework
      readonlyRootFilesystem = true  # Meets user requirement / Checkov CKV_AWS_249
      privileged             = false # Meets user requirement / Checkov CKV_AWS_290

      # Stripping Linux capabilities down to zero for defense in depth
      linuxParameters = {
        capabilities = {
          drop = ["ALL"]
        }
      }

      # Logging Infrastructure Configuration
      logConfiguration = {
        logDriver = "awslogs" # Meets user requirement / Checkov CKV_AWS_289
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.ecs_log_group.name
          "awslogs-region"        = data.aws_region.current.name
          "awslogs-stream-prefix" = "container"
        }
      }

      portMappings = [
        {
          containerPort = 8080
          hostPort      = 8080
          protocol      = "tcp"
        }
      ]
    }
  ])

  tags = {
    Environment = var.environment
  }
}