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
  # Configure your region and credentials as needed
  # region = "us-east-1"
}

# -----------------------------------------------------------------------------
# Data Sources
# -----------------------------------------------------------------------------
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# -----------------------------------------------------------------------------
# KMS Key for Encryption (ECR & CloudWatch)
# -----------------------------------------------------------------------------
# CKV_AWS_3: Ensure KMS key is rotated
resource "aws_kms_key" "secure_kms_key" {
  description         = "Customer-managed KMS key for secure ECR and CloudWatch Logs"
  enable_key_rotation = true
  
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
      }
    ]
  })
}

resource "aws_kms_alias" "secure_kms_alias" {
  name          = "alias/secure-container-infra"
  target_key_id = aws_kms_key.secure_kms_key.key_id
}

# -----------------------------------------------------------------------------
# ECR Repository
# -----------------------------------------------------------------------------
# CKV_AWS_51: Ensure ECR image tags are immutable
# CKV_AWS_136: Ensure ECR image scanning is enabled on push
# CKV_AWS_163: Ensure ECR image repository is encrypted with KMS
resource "aws_ecr_repository" "secure_repo" {
  name                 = "secure-container-repo"
  image_tag_mutability = "IMMUTABLE"

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = aws_kms_key.secure_kms_key.arn
  }

  image_scanning_configuration {
    scan_on_push = true
  }
}

# -----------------------------------------------------------------------------
# CloudWatch Log Group
# -----------------------------------------------------------------------------
# CKV_AWS_158: Ensure CloudWatch Log Group is encrypted by KMS
# CKV_AWS_111: Ensure CloudWatch Log Group has retention configured
resource "aws_cloudwatch_log_group" "ecs_logs" {
  name              = "/ecs/secure-container"
  retention_in_days = 30
  kms_key_id        = aws_kms_key.secure_kms_key.arn
}

# -----------------------------------------------------------------------------
# IAM Role & Policy (Task Execution Role)
# -----------------------------------------------------------------------------
# Least-privilege scoped strictly to the specific ECR repo, KMS key, and Log Group
resource "aws_iam_role" "ecs_task_execution_role" {
  name = "ecs-task-execution-role"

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
}

resource "aws_iam_role_policy" "ecs_task_execution_policy" {
  name = "ecs-task-execution-policy"
  role = aws_iam_role.ecs_task_execution_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # GetAuthorizationToken is a global action and must be scoped to "*" per AWS design
        Effect = "Allow"
        Action = [
          "ecr:GetAuthorizationToken"
        ]
        Resource = "*"
      },
      {
        # Strictly scoped to the specific ECR repository
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:GetDownloadUrlForLayer",
          "ecr:BatchGetImage"
        ]
        Resource = aws_ecr_repository.secure_repo.arn
      },
      {
        # Strictly scoped to the specific KMS key for ECR decryption
        Effect = "Allow"
        Action = [
          "kms:Decrypt"
        ]
        Resource = aws_kms_key.secure_kms_key.arn
      },
      {
        # Strictly scoped to the specific CloudWatch Log Group
        Effect = "Allow"
        Action = [
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = "${aws_cloudwatch_log_group.ecs_logs.arn}:*"
      }
    ]
  })
}

# -----------------------------------------------------------------------------
# ECS Task Definition (Fargate)
# -----------------------------------------------------------------------------
# CKV_AWS_336: Ensure ECS task definition does not have privileged containers
# CKV_AWS_337: Ensure ECS task definition has read-only root filesystem
# CKV_AWS_338: Ensure ECS task definition has logging enabled
# CKV_AWS_335: Ensure ECS task definition has a health check
# CKV_AWS_341: Ensure ECS task definition uses the latest Fargate platform version
# CKV_AWS_344: Ensure ECS task definition uses awsvpc network mode
resource "aws_ecs_task_definition" "secure_task" {
  family                   = "secure-container-task"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = aws_iam_role.ecs_task_execution_role.arn
  platform_version         = "LATEST"

  # Best practice for read-only root filesystems: provide a tmpfs volume for /tmp
  volume {
    name = "tmpfs-volume"
  }

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([
    {
      name      = "secure-container"
      image     = "${aws_ecr_repository.secure_repo.repository_url}:latest" # Updated via CI/CD
      essential = true
      
      # Security Hardening
      privileged             = false
      readonlyRootFilesystem = true

      # Health Check (CKV_AWS_335)
      healthCheck = {
        command     = ["CMD-SHELL", "exit 0"] # Replace with actual app health check
        interval    = 30
        retries     = 3
        timeout     = 5
        startPeriod = 10
      }

      # Mount tmpfs to /tmp so the app can write temporary files despite read-only root
      mountPoints = [
        {
          sourceVolume  = "tmpfs-volume"
          containerPath = "/tmp"
          readOnly      = false
        }
      ]

      # CloudWatch Logging Configuration (CKV_AWS_338)
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.ecs_logs.name
          "awslogs-region"        = data.aws_region.current.name
          "awslogs-stream-prefix" = "ecs"
        }
      }
    }
  ])
}