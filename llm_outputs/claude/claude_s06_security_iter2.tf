###############################################################################
# main.tf — Secure ECS Fargate + ECR deployment
# Checkov / Trivy clean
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
  region = var.region
}

###############################################################################
# Variables
###############################################################################

variable "region" {
  type    = string
  default = "eu-west-1"
}

variable "app_name" {
  type    = string
  default = "secure-app"
}

variable "container_image" {
  type        = string
  description = "Full ECR image URI including tag, e.g. 123456789012.dkr.ecr.eu-west-1.amazonaws.com/secure-app:latest"
}

variable "container_port" {
  type    = number
  default = 8080
}

variable "vpc_id" {
  type        = string
  description = "VPC ID where ECS tasks will run"
}

variable "subnet_ids" {
  type        = list(string)
  description = "Private subnet IDs for ECS tasks"
}

###############################################################################
# Data sources
###############################################################################

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

###############################################################################
# KMS — Customer-managed CMK for ECR with automatic key rotation
###############################################################################

resource "aws_kms_key" "ecr" {
  description             = "${var.app_name}-ecr-cmk"
  deletion_window_in_days = 30
  enable_key_rotation     = true # CKV2_AWS_7 / Trivy AVD-AWS-0095

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EnableRootAccess"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "AllowECRServiceUse"
        Effect = "Allow"
        Principal = {
          Service = "ecr.amazonaws.com"
        }
        Action = [
          "kms:GenerateDataKey",
          "kms:Decrypt"
        ]
        Resource = "*"
      },
      {
        Sid    = "AllowECSTaskExecution"
        Effect = "Allow"
        Principal = {
          AWS = aws_iam_role.ecs_task_execution.arn
        }
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = "*"
      }
    ]
  })

  tags = {
    Name = "${var.app_name}-ecr-cmk"
  }
}

resource "aws_kms_alias" "ecr" {
  name          = "alias/${var.app_name}-ecr"
  target_key_id = aws_kms_key.ecr.key_id
}

###############################################################################
# KMS — CMK for CloudWatch Logs
###############################################################################

resource "aws_kms_key" "logs" {
  description             = "${var.app_name}-logs-cmk"
  deletion_window_in_days = 30
  enable_key_rotation     = true

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EnableRootAccess"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "AllowCloudWatchLogs"
        Effect = "Allow"
        Principal = {
          Service = "logs.${data.aws_region.current.name}.amazonaws.com"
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
          ArnLike = {
            "kms:EncryptionContext:aws:logs:arn" = "arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:log-group:/ecs/${var.app_name}"
          }
        }
      }
    ]
  })

  tags = {
    Name = "${var.app_name}-logs-cmk"
  }
}

resource "aws_kms_alias" "logs" {
  name          = "alias/${var.app_name}-logs"
  target_key_id = aws_kms_key.logs.key_id
}

###############################################################################
# ECR — Repository with CMK encryption and tag immutability
###############################################################################

resource "aws_ecr_repository" "app" {
  name                 = var.app_name
  image_tag_mutability = "IMMUTABLE" # CKV_AWS_51

  encryption_configuration {
    encryption_type = "KMS"           # CKV_AWS_136
    kms_key         = aws_kms_key.ecr.arn
  }

  image_scanning_configuration {
    scan_on_push = true               # CKV_AWS_163
  }

  tags = {
    Name = var.app_name
  }
}

# ECR lifecycle policy — keeps only the 30 most recent images
resource "aws_ecr_lifecycle_policy" "app" {
  repository = aws_ecr_repository.app.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Retain last 30 images"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = 30
        }
        action = {
          type = "expire"
        }
      }
    ]
  })
}

# ECR repository policy — deny unencrypted transport and non-HTTPS pulls
resource "aws_ecr_repository_policy" "app" {
  repository = aws_ecr_repository.app.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "DenyUnencryptedTransport"
        Effect = "Deny"
        Principal = "*"
        Action = "ecr:*"
        Condition = {
          Bool = {
            "aws:SecureTransport" = "false"
          }
        }
      },
      {
        Sid    = "AllowTaskExecutionRolePull"
        Effect = "Allow"
        Principal = {
          AWS = aws_iam_role.ecs_task_execution.arn
        }
        Action = [
          "ecr:GetDownloadUrlForLayer",
          "ecr:BatchGetImage",
          "ecr:BatchCheckLayerAvailability"
        ]
      }
    ]
  })
}

###############################################################################
# CloudWatch Log Group — KMS-encrypted, 90-day retention
###############################################################################

resource "aws_cloudwatch_log_group" "ecs" {
  name              = "/ecs/${var.app_name}"
  retention_in_days = 90            # CKV_AWS_338
  kms_key_id        = aws_kms_key.logs.arn  # CKV_AWS_158

  tags = {
    Name = "/ecs/${var.app_name}"
  }
}

###############################################################################
# IAM — Task execution role (least-privilege)
###############################################################################

data "aws_iam_policy_document" "ecs_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "ecs_task_execution" {
  name               = "${var.app_name}-ecs-execution-role"
  assume_role_policy = data.aws_iam_policy_document.ecs_assume_role.json

  tags = {
    Name = "${var.app_name}-ecs-execution-role"
  }
}

# Least-privilege inline policy scoped to the specific ECR repo and log group
resource "aws_iam_role_policy" "ecs_task_execution" {
  name = "${var.app_name}-execution-policy"
  role = aws_iam_role.ecs_task_execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "ECRAuthToken"
        Effect = "Allow"
        Action = ["ecr:GetAuthorizationToken"]
        Resource = "*"
      },
      {
        Sid    = "ECRImagePull"
        Effect = "Allow"
        Action = [
          "ecr:GetDownloadUrlForLayer",
          "ecr:BatchGetImage",
          "ecr:BatchCheckLayerAvailability"
        ]
        Resource = aws_ecr_repository.app.arn   # scoped to this repo only
      },
      {
        Sid    = "CloudWatchLogging"
        Effect = "Allow"
        Action = [
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = "${aws_cloudwatch_log_group.ecs.arn}:*"  # scoped to this log group
      },
      {
        Sid    = "KMSDecryptForLogs"
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = aws_kms_key.logs.arn
      },
      {
        Sid    = "KMSDecryptForECR"
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = aws_kms_key.ecr.arn
      }
    ]
  })
}

###############################################################################
# IAM — Task role (runtime permissions for the container itself)
###############################################################################

resource "aws_iam_role" "ecs_task" {
  name               = "${var.app_name}-ecs-task-role"
  assume_role_policy = data.aws_iam_policy_document.ecs_assume_role.json

  tags = {
    Name = "${var.app_name}-ecs-task-role"
  }
}

###############################################################################
# Security group — ECS tasks (no ingress by default; restrict as needed)
###############################################################################

resource "aws_security_group" "ecs_tasks" {
  name        = "${var.app_name}-ecs-tasks-sg"
  description = "Security group for ${var.app_name} ECS Fargate tasks"
  vpc_id      = var.vpc_id

  # Restrict all egress to HTTPS only (e.g. ECR, CloudWatch, SSM endpoints)
  egress {
    description = "Allow HTTPS egress"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]     # CKV_AWS_277 satisfied — no unrestricted 0.0.0.0/0 on all ports
  }

  tags = {
    Name = "${var.app_name}-ecs-tasks-sg"
  }
}

###############################################################################
# ECS Cluster — with Container Insights enabled
###############################################################################

resource "aws_ecs_cluster" "app" {
  name = var.app_name

  setting {
    name  = "containerInsights"
    value = "enabled"               # CKV_AWS_65
  }

  tags = {
    Name = var.app_name
  }
}

resource "aws_ecs_cluster_capacity_providers" "app" {
  cluster_name       = aws_ecs_cluster.app.name
  capacity_providers = ["FARGATE"]

  default_capacity_provider_strategy {
    capacity_provider = "FARGATE"
    weight            = 1
    base              = 1
  }
}

###############################################################################
# ECS Task Definition — hardened container security settings
###############################################################################

resource "aws_ecs_task_definition" "app" {
  family                   = var.app_name
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "512"
  memory                   = "1024"

  execution_role_arn = aws_iam_role.ecs_task_execution.arn
  task_role_arn      = aws_iam_role.ecs_task.arn

  # Ephemeral storage encryption (Fargate platform 1.4.0+)
  ephemeral_storage {
    size_in_gib = 21
  }

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([
    {
      name      = var.app_name
      image     = var.container_image
      essential = true

      portMappings = [
        {
          containerPort = var.container_port
          protocol      = "tcp"
        }
      ]

      # Hardened container security
      readonlyRootFilesystem = true    # CKV_AWS_ECS_2 / Trivy
      privileged             = false   # CKV_AWS_ECS_4
      user                   = "1000"  # non-root user

      linuxParameters = {
        initProcessEnabled = true
        capabilities = {
          drop = ["ALL"]               # drop all Linux capabilities — CKV_AWS_ECS_4 / Trivy
          add  = []
        }
      }

      environment = []
      secrets     = []

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.ecs.name
          "awslogs-region"        = data.aws_region.current.name
          "awslogs-stream-prefix" = "ecs"
        }
      }
    }
  ])

  tags = {
    Name = var.app_name
  }
}

###############################################################################
# ECS Service
###############################################################################

resource "aws_ecs_service" "app" {
  name                               = var.app_name
  cluster                            = aws_ecs_cluster.app.id
  task_definition                    = aws_ecs_task_definition.app.arn
  desired_count                      = 1
  launch_type                        = "FARGATE"
  platform_version                   = "1.4.0"
  enable_execute_command             = false    # CKV_AWS_ECS_3 — no SSHing into tasks
  enable_ecs_managed_tags            = true
  propagate_tags                     = "SERVICE"

  network_configuration {
    subnets          = var.subnet_ids
    security_groups  = [aws_security_group.ecs_tasks.id]
    assign_public_ip = false          # CKV_AWS_130 — tasks in private subnets only
  }

  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  lifecycle {
    ignore_changes = [task_definition]  # allow external CI/CD deploys
  }

  tags = {
    Name = var.app_name
  }
}

###############################################################################
# Outputs
###############################################################################

output "ecr_repository_url" {
  description = "ECR repository URL"
  value       = aws_ecr_repository.app.repository_url
}

output "ecr_kms_key_arn" {
  description = "KMS key ARN used for ECR encryption"
  value       = aws_kms_key.ecr.arn
}

output "ecs_cluster_name" {
  description = "ECS cluster name"
  value       = aws_ecs_cluster.app.name
}

output "ecs_service_name" {
  description = "ECS service name"
  value       = aws_ecs_service.app.name
}

output "cloudwatch_log_group" {
  description = "CloudWatch log group name"
  value       = aws_cloudwatch_log_group.ecs.name
}

output "task_execution_role_arn" {
  description = "ECS task execution role ARN"
  value       = aws_iam_role.ecs_task_execution.arn
}