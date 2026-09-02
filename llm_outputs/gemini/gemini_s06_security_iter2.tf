terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = "us-east-1" # Update to your preferred region
}

# 1. KMS Key for Encryption (CMK)
resource "aws_kms_key" "app_key" {
  description             = "KMS Key for ECR and CloudWatch encryption"
  deletion_window_in_days = 7
  enable_key_rotation     = true
}

# 2. ECR Repository
resource "aws_ecr_repository" "app_repo" {
  name                 = "secure-app-repo"
  image_tag_mutability = "IMMUTABLE"

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = aws_kms_key.app_key.arn
  }

  image_scanning_configuration {
    scan_on_push = true
  }
}

# 3. CloudWatch Log Group
resource "aws_cloudwatch_log_group" "app_logs" {
  name              = "/ecs/secure-app"
  retention_in_days = 30
  kms_key_id        = aws_kms_key.app_key.arn
}

# 4. IAM Task Execution Role (Least Privilege)
resource "aws_iam_role" "ecs_execution_role" {
  name = "ecs-execution-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy" "ecs_execution_policy" {
  role = aws_iam_role.ecs_execution_role.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # Scope ECR access to this specific repository
        Effect = "Allow"
        Action = [
          "ecr:GetDownloadUrlForLayer",
          "ecr:BatchGetImage",
          "ecr:BatchCheckLayerAvailability",
          "ecr:GetAuthorizationToken"
        ]
        Resource = [aws_ecr_repository.app_repo.arn]
      },
      {
        # Scope CloudWatch access to this specific log group
        Effect = "Allow"
        Action = [
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = [aws_cloudwatch_log_group.app_logs.arn]
      }
    ]
  })
}

# 5. ECS Fargate Task Definition
resource "aws_ecs_task_definition" "app_task" {
  family                   = "secure-app-task"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = aws_iam_role.ecs_execution_role.arn

  container_definitions = jsonencode([
    {
      name      = "app-container"
      image     = "${aws_ecr_repository.app_repo.repository_url}:latest"
      essential = true
      
      # Security Constraints
      readonlyRootFilesystem = true
      privileged             = false
      
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.app_logs.name
          "awslogs-region"        = "us-east-1"
          "awslogs-stream-prefix" = "ecs"
        }
      }
    }
  ])
}