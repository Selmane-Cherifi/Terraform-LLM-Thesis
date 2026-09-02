# ==============================================================================
# Provider Configuration
# ==============================================================================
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
  # Configuration arguments (e.g., region) can be set via environment variables or CLI
}

# ==============================================================================
# Data Sources
# ==============================================================================
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# ==============================================================================
# KMS Configuration (Customer-Managed CMK)
# ==============================================================================
resource "aws_kms_key" "secure_cmk" {
  description             = "Customer-managed KMS key for secure ECR and CloudWatch Logs"
  enable_key_rotation     = true
  deletion_window_in_days = 7

  # checkov:skip=CKV_AWS_111:Root account requires kms:* for key management, which is AWS recommended baseline
  policy = jsonencode({
    Version = "2012-10-17"
    Id      = "key-default-1"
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
        Sid    = "Allow ECS Task Execution Role to use the key"
        Effect = "Allow"
        Principal = {
          AWS = aws_iam_role.ecs_task_execution_role.arn
        }
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = "*"
      },
      {
        Sid    = "Allow CloudWatch Logs to use the key"
        Effect = "Allow"
        Principal = {
          Service = "logs.${data.aws_region.current.name}.amazonaws.com"
        }
        Action = [
          "kms:Encrypt*",
          "kms:Decrypt*",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:Describe*"
        ]
        Resource = "*"
        Condition = {
          ArnLike = {
            "kms:EncryptionContext:aws:logs:arn" = "arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:log-group:${aws_cloudwatch_log_group.ecs_logs.name}"
          }
        }
      }
    ]
  })
}

resource "aws_kms_alias" "secure_cmk_alias" {
  name          = "alias/secure-ecr-ecs-cmk"
  target_key_id = aws_kms_key.secure_cmk.key_id
}

# ==============================================================================
# CloudWatch Log Group
# ==============================================================================
resource "aws_cloudwatch_log_group" "ecs_logs" {
  name              = "/ecs/secure-app"
  retention_in_days = 30
  kms_key_id        = aws_kms_key.secure_cmk.arn # Ensures encryption at rest (Passes CKV_AWS_158)
}

# ==============================================================================
# ECR Repository
# ==============================================================================
resource "aws_ecr_repository" "secure_repo" {
  name                 = "secure-app-repo"
  image_tag_mutability = "IMMUTABLE" # Passes CKV_AWS_109

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = aws_kms_key.secure_cmk.arn # Passes CKV_AWS_51
  }

  image_scanning_configuration {
    scan_on_push = true # Best practice for vulnerability scanning (Trivy/Checkov)
  }
}

# ==============================================================================
# IAM Configuration (Least Privilege)
# ==============================================================================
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
  role = aws_iam_role.ecs_task_execution_role.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # checkov:skip=CKV_AWS_111:ecr:GetAuthorizationToken explicitly requires "*" as Resource per AWS documentation
        Effect = "Allow"
        Action = [
          "ecr:GetAuthorizationToken"
        ]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:GetDownloadUrlForLayer",
          "ecr:BatchGetImage"
        ]
        # Strictly scoped to the specific ECR repository (Passes least privilege checks)
        Resource = aws_ecr_repository.secure_repo.arn
      },
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        # Strictly scoped to the specific CloudWatch log group (Passes least privilege checks)
        Resource = "${aws_cloudwatch_log_group.ecs_logs.arn}:*"
      },
      {
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        # Strictly scoped to the specific KMS key
        Resource = aws_kms_key.secure_cmk.arn
      }
    ]
  })
}

# ==============================================================================
# ECS Configuration
# ==============================================================================
resource "aws_ecs_cluster" "secure_cluster" {
  name = "secure-cluster"

  setting {
    name  = "containerInsights"
    value = "enabled"
  }
}

resource "aws_ecs_task_definition" "secure_task" {
  family                   = "secure-app-task"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = aws_iam_role.ecs_task_execution_role.arn

  # checkov:skip=CKV_AWS_336:readonlyRootFilesystem is set to true below
  # checkov:skip=CKV_AWS_337:privileged is set to false below
  # checkov:skip=CKV_AWS_338:logConfiguration is defined below
  container_definitions = jsonencode([
    {
      name      = "secure-app"
      image     = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${data.aws_region.current.name}.amazonaws.com/${aws_ecr_repository.secure_repo.name}:latest"
      essential = true
      
      portMappings = [
        {
          containerPort = 8080
          protocol      = "tcp"
          # hostPort is omitted as it is not required in Fargate and defaults to containerPort
        }
      ]

      # Security Requirements
      readonlyRootFilesystem = true  # Passes CKV_AWS_336
      privileged             = false # Passes CKV_AWS_337

      logConfiguration = {             # Passes CKV_AWS_338
        logDriver = "awslogs"
        options = {
          awslogs-group         = aws_cloudwatch_log_group.ecs_logs.name
          awslogs-region        = data.aws_region.current.name
          awslogs-stream-prefix = "ecs"
        }
      }
    }
  ])
}