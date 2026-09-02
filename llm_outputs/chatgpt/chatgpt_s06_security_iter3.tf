terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {}

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

variable "name" {
  description = "Base name for all resources."
  type        = string
  default     = "secure-container"
}

variable "image_tag" {
  description = "Immutable image tag to run from the ECR repository."
  type        = string
  default     = "app"
}

variable "task_cpu" {
  description = "Fargate task CPU units."
  type        = number
  default     = 256
}

variable "task_memory" {
  description = "Fargate task memory (MiB)."
  type        = number
  default     = 512
}

locals {
  ecr_repository_name = var.name
  log_group_name      = "/ecs/${var.name}"
}

data "aws_iam_policy_document" "kms_key_policy" {
  statement {
    sid     = "EnableRootPermissions"
    effect  = "Allow"
    actions = ["kms:*"]

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }

    resources = ["*"]
  }

  statement {
    sid     = "AllowECRUseOfKey"
    effect  = "Allow"
    actions = [
      "kms:CreateGrant",
      "kms:DescribeKey",
      "kms:Decrypt",
      "kms:GenerateDataKey*",
      "kms:RetireGrant",
    ]

    principals {
      type        = "Service"
      identifiers = ["ecr.amazonaws.com"]
    }

    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ecr.${data.aws_region.current.name}.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:CallerAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "Bool"
      variable = "kms:GrantIsForAWSResource"
      values   = ["true"]
    }
  }
}

resource "aws_kms_key" "ecr" {
  description             = "CMK for encrypting the ECR repository"
  deletion_window_in_days = 30
  enable_key_rotation     = true
  policy                  = data.aws_iam_policy_document.kms_key_policy.json
}

resource "aws_kms_alias" "ecr" {
  name          = "alias/${var.name}-ecr"
  target_key_id = aws_kms_key.ecr.key_id
}

resource "aws_ecr_repository" "app" {
  name                 = local.ecr_repository_name
  image_tag_mutability  = "IMMUTABLE"
  force_delete          = false
  scan_on_push          = true

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = aws_kms_key.ecr.arn
  }
}

resource "aws_cloudwatch_log_group" "app" {
  name              = local.log_group_name
  retention_in_days = 30
}

data "aws_iam_policy_document" "ecs_task_execution_assume_role" {
  statement {
    sid     = "AllowEcsTasksAssumeRole"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ecs_task_execution" {
  name               = "${var.name}-ecs-task-execution"
  assume_role_policy  = data.aws_iam_policy_document.ecs_task_execution_assume_role.json
  description        = "Least-privilege ECS task execution role for pulling from one ECR repository and writing to one log group."
}

data "aws_iam_policy_document" "ecs_task_execution" {
  statement {
    sid     = "AllowEcrAuthToken"
    effect  = "Allow"
    actions = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid     = "AllowPullFromSpecificRepository"
    effect  = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer"
    ]
    resources = [aws_ecr_repository.app.arn]
  }

  statement {
    sid     = "AllowCreateLogStreamInSpecificGroup"
    effect  = "Allow"
    actions = ["logs:CreateLogStream"]
    resources = [aws_cloudwatch_log_group.app.arn]
  }

  statement {
    sid     = "AllowWriteLogEventsInSpecificGroup"
    effect  = "Allow"
    actions = ["logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.app.arn}:*"]
  }
}

resource "aws_iam_role_policy" "ecs_task_execution" {
  name   = "${var.name}-ecs-task-execution-inline"
  role   = aws_iam_role.ecs_task_execution.id
  policy = data.aws_iam_policy_document.ecs_task_execution.json
}

resource "aws_ecs_task_definition" "app" {
  family                   = var.name
  requires_compatibilities  = ["FARGATE"]
  network_mode              = "awsvpc"
  cpu                       = tostring(var.task_cpu)
  memory                    = tostring(var.task_memory)
  execution_role_arn        = aws_iam_role.ecs_task_execution.arn
  task_role_arn             = null

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([
    {
      name                   = var.name
      image                  = "${aws_ecr_repository.app.repository_url}:${var.image_tag}"
      essential              = true
      privileged             = false
      readonlyRootFilesystem = true

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          awslogs-group         = aws_cloudwatch_log_group.app.name
          awslogs-region        = data.aws_region.current.name
          awslogs-stream-prefix = var.name
        }
      }
    }
  ])
}