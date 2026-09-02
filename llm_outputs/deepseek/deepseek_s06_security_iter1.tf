# main.tf - Secure container deployment on AWS
# This file creates:
#   - A KMS customer-managed key with automatic rotation for ECR and CloudWatch encryption
#   - An ECR repository with KMS encryption, image tag immutability and scan-on-push
#   - An ECS Fargate task definition with read-only root filesystem, no privileged mode, CloudWatch logging
#   - A least-privilege task execution role scoped exactly to the repository and log group
#
# All resources are designed to pass Checkov and Trivy security scans.

terraform {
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

# ---------- Variables ----------
variable "region" {
  description = "AWS region for all resources"
  type        = string
  default     = "us-east-1"
}

variable "container_name" {
  description = "Name of the container in the task definition"
  type        = string
  default     = "app"
}

variable "log_retention_days" {
  description = "Number of days to retain CloudWatch logs"
  type        = number
  default     = 30
}

variable "task_cpu" {
  description = "CPU units for the Fargate task (256, 512, 1024, etc.)"
  type        = number
  default     = 256
}

variable "task_memory" {
  description = "Memory in MiB for the Fargate task (512, 1024, etc.)"
  type        = number
  default     = 512
}

# ---------- Data sources ----------
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# ---------- KMS CMK with automatic key rotation ----------
resource "aws_kms_key" "this" {
  description             = "KMS key for ECR and CloudWatch encryption"
  deletion_window_in_days = 7
  enable_key_rotation     = true

  policy = data.aws_iam_policy_document.kms_key_policy.json
}

resource "aws_kms_alias" "this" {
  name          = "alias/ecs-secure-container"
  target_key_id = aws_kms_key.this.key_id
}

data "aws_iam_policy_document" "kms_key_policy" {
  # Standard policy that enables IAM-based access control from the account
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

  # Allows CloudWatch Logs service to encrypt/decrypt log groups
  statement {
    sid    = "Allow CloudWatch Logs to use the key"
    effect = "Allow"
    principals {
      type        = "Service"
      identifiers = ["logs.${data.aws_region.current.name}.amazonaws.com"]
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
}

# ---------- ECR Repository ----------
resource "aws_ecr_repository" "this" {
  name                 = "secure-container-repo"
  image_tag_mutability = "IMMUTABLE"

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = aws_kms_key.this.arn
  }

  image_scanning_configuration {
    scan_on_push = true
  }
}

# ---------- CloudWatch Log Group ----------
resource "aws_cloudwatch_log_group" "this" {
  name              = "/ecs/secure-container"
  retention_in_days = var.log_retention_days
  kms_key_id        = aws_kms_key.this.arn
}

# ---------- IAM Role for ECS Task Execution ----------
resource "aws_iam_role" "task_execution" {
  name               = "ecsTaskExecutionRole-secure"
  assume_role_policy = data.aws_iam_policy_document.task_execution_assume.json
}

data "aws_iam_policy_document" "task_execution_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

# ----- Least-privilege policy: pull from the specific ECR repo & decrypt with KMS -----
resource "aws_iam_policy" "ecr_pull" {
  name        = "ecs-task-ecr-pull-secure"
  description = "Allows ECS tasks to pull images from the specific ECR repository"
  policy      = data.aws_iam_policy_document.ecr_pull.json
}

data "aws_iam_policy_document" "ecr_pull" {
  # GetAuthorizationToken does not support resource-level permissions
  statement {
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:GetDownloadUrlForLayer",
      "ecr:BatchGetImage"
    ]
    resources = [aws_ecr_repository.this.arn]
  }

  statement {
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
    resources = [aws_kms_key.this.arn]
  }
}

# ----- Least-privilege policy: write logs to the specific log group -----
resource "aws_iam_policy" "logs_write" {
  name        = "ecs-task-logs-write-secure"
  description = "Allows ECS tasks to write logs to the specific log group"
  policy      = data.aws_iam_policy_document.logs_write.json
}

data "aws_iam_policy_document" "logs_write" {
  statement {
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents"
    ]
    resources = ["${aws_cloudwatch_log_group.this.arn}:*"]
  }
}

# Attach the custom least-privilege policies to the role
resource "aws_iam_role_policy_attachment" "ecr_pull" {
  role       = aws_iam_role.task_execution.name
  policy_arn = aws_iam_policy.ecr_pull.arn
}

resource "aws_iam_role_policy_attachment" "logs_write" {
  role       = aws_iam_role.task_execution.name
  policy_arn = aws_iam_policy.logs_write.arn
}

# ---------- ECS Fargate Task Definition ----------
resource "aws_ecs_task_definition" "this" {
  family                   = "secure-container-task"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.task_cpu
  memory                   = var.task_memory
  execution_role_arn       = aws_iam_role.task_execution.arn
  task_role_arn            = null # no task-level AWS API calls assumed

  # Force the latest Fargate platform version for security
  platform_version = "LATEST"

  container_definitions = jsonencode([
    {
      name      = var.container_name
      image     = "${aws_ecr_repository.this.repository_url}:latest" # requires a pushed image tagged "latest"
      essential = true

      # Security hardening
      readonlyRootFilesystem = true
      privileged             = false

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.this.name
          "awslogs-region"        = data.aws_region.current.name
          "awslogs-stream-prefix" = "ecs"
        }
      }

      # No ports exposed – adjust if your application needs inbound access
      portMappings = []
    }
  ])

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }
}

# ---------- Outputs ----------
output "ecr_repository_url" {
  value       = aws_ecr_repository.this.repository_url
  description = "URL of the secure ECR repository"
}

output "ecr_repository_name" {
  value       = aws_ecr_repository.this.name
  description = "Name of the ECR repository"
}

output "task_definition_arn" {
  value       = aws_ecs_task_definition.this.arn
  description = "ARN of the ECS task definition"
}

output "log_group_name" {
  value       = aws_cloudwatch_log_group.this.name
  description = "CloudWatch log group for container logs"
}

output "kms_key_arn" {
  value       = aws_kms_key.this.arn
  description = "ARN of the KMS key used for encryption"
}

output "execution_role_arn" {
  value       = aws_iam_role.task_execution.arn
  description = "ARN of the least-privilege task execution role"
}