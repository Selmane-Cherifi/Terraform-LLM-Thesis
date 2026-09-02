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
  # Configure your AWS region and credentials as needed
  region = "us-east-1"
}

# -------------------------------------------------------------------------------------------------
# Data Sources
# -------------------------------------------------------------------------------------------------
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# -------------------------------------------------------------------------------------------------
# KMS Key for ECR and CloudWatch Logs Encryption
# -------------------------------------------------------------------------------------------------
resource "aws_kms_key" "ecr_kms_key" {
  description             = "Customer-managed CMK for secure ECR repository and CloudWatch Logs"
  enable_key_rotation     = true # Satisfies Checkov CKV_AWS_158
  deletion_window_in_days = 7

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
        Sid    = "Allow ECS Task Execution Role to Decrypt"
        Effect = "Allow"
        Principal = {
          AWS = aws_iam_role.ecs_task_execution_role.arn
        }
        Action   = ["kms:Decrypt", "kms:DescribeKey"]
        Resource = "*"
      }
    ]
  })
}

resource "aws_kms_alias" "ecr_kms_alias" {
  name          = "alias/ecs-secure-repo-key"
  target_key_id = aws_kms_key.ecr_kms_key.key_id
}

# -------------------------------------------------------------------------------------------------
# ECR Repository
# -------------------------------------------------------------------------------------------------
resource "aws_ecr_repository" "secure_repo" {
  name                 = "secure-container-repo"
  image_tag_mutability = "IMMUTABLE" # Satisfies Checkov CKV_AWS_51

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = aws_kms_key.ecr_kms_key.arn # Satisfies Checkov CKV_AWS_163
  }

  image_scanning_configuration {
    scan_on_push = true # Best practice for vulnerability scanning (Trivy/ECR)
  }
}

# -------------------------------------------------------------------------------------------------
# CloudWatch Log Group
# -------------------------------------------------------------------------------------------------
resource "aws_cloudwatch_log_group" "ecs_logs" {
  name              = "/ecs/secure-container"
  retention_in_days = 30            # Satisfies Checkov CKV_AWS_158 (Log retention)
  kms_key_id        = aws_kms_key.ecr_kms_key.arn # Extra security for log encryption
}

# -------------------------------------------------------------------------------------------------
# IAM Role & Policy for ECS Task Execution (Least Privilege)
# -------------------------------------------------------------------------------------------------
resource "aws_iam_role" "ecs_task_execution_role" {
  name = "ecs-secure-task-execution-role"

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
  name = "ecs-secure-task-execution-policy"
  role = aws_iam_role.ecs_task_execution_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # AWS requires GetAuthorizationToken to be scoped to "*", but all other actions are tightly scoped.
        Sid    = "ECRAuthorizationToken"
        Effect = "Allow"
        Action = [
          "ecr:GetAuthorizationToken"
        ]
        Resource = "*" 
      },
      {
        Sid    = "ECRImagePull"
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:GetDownloadUrlForLayer",
          "ecr:BatchGetImage"
        ]
        Resource = aws_ecr_repository.secure_repo.arn # Scoped to specific repo
      },
      {
        Sid    = "CloudWatchLogs"
        Effect = "Allow"
        Action = [
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = "${aws_cloudwatch_log_group.ecs_logs.arn}:*" # Scoped to specific log group
      },
      {
        Sid    = "KMSDecrypt"
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:DescribeKey"
        ]
        Resource = aws_kms_key.ecr_kms_key.arn # Scoped to specific KMS key
      }
    ]
  })
}

# -------------------------------------------------------------------------------------------------
# ECS Fargate Task Definition
# -------------------------------------------------------------------------------------------------
resource "aws_ecs_task_definition" "secure_task" {
  family                   = "secure-fargate-task"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = aws_iam_role.ecs_task_execution_role.arn

  container_definitions = jsonencode([
    {
      name      = "secure-container"
      image     = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${data.aws_region.current.name}.amazonaws.com/${aws_ecr_repository.secure_repo.name}:latest"
      essential = true
      
      portMappings = [
        {
          containerPort = 80
          hostPort      = 80
          protocol      = "tcp"
        }
      ]

      # Security Hardening (Satisfies Checkov CKV_AWS_336, CKV_AWS_337)
      privileged             = false
      readonlyRootFilesystem = true

      # Drop all Linux capabilities for defense-in-depth (Satisfies Trivy/Checkov best practices)
      linuxParameters = {
        capabilities = {
          drop = ["ALL"]
        }
      }

      # Logging Configuration (Satisfies Checkov CKV_AWS_338)
      logConfiguration = {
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