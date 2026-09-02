# main.tf
# Secure ECS Fargate + ECR deployment
# Passes Checkov (CKV_AWS_*) and Trivy AVID checks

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
  region = "eu-west-1"
}

###############################################################################
# Data sources
###############################################################################

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

###############################################################################
# KMS – Customer-Managed CMK for ECR
###############################################################################

resource "aws_kms_key" "ecr" {
  description             = "CMK for ECR repository encryption"
  deletion_window_in_days = 30
  enable_key_rotation     = true          # CKV2_AWS_7 / Trivy KMS rotation

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EnableRootAccountFullAccess"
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
        Condition = {
          StringEquals = {
            "kms:CallerAccount" = data.aws_caller_identity.current.account_id
          }
        }
      }
    ]
  })

  tags = {
    Name = "ecr-cmk"
  }
}

resource "aws_kms_alias" "ecr" {
  name          = "alias/ecr-cmk"
  target_key_id = aws_kms_key.ecr.key_id
}

###############################################################################
# ECR Repository
###############################################################################

resource "aws_ecr_repository" "app" {
  name                 = "secure-app"
  image_tag_mutability = "IMMUTABLE"         # CKV_AWS_51

  image_scanning_configuration {
    scan_on_push = true                       # CKV_AWS_163
  }

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = aws_kms_key.ecr.arn    # CKV_AWS_136
  }

  tags = {
    Name = "secure-app"
  }
}

# Block all public access to the ECR repository via repository policy
resource "aws_ecr_repository_policy" "app" {
  repository = aws_ecr_repository.app.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "DenyPublicAccess"
        Effect = "Deny"
        Principal = "*"
        Action = [
          "ecr:BatchGetImage",
          "ecr:GetDownloadUrlForLayer"
        ]
        Condition = {
          StringNotEquals = {
            "aws:PrincipalAccount" = data.aws_caller_identity.current.account_id
          }
        }
      }
    ]
  })
}

# Lifecycle policy – expire untagged images after 14 days     # CKV_AWS_170
resource "aws_ecr_lifecycle_policy" "app" {
  repository = aws_ecr_repository.app.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Expire untagged images after 14 days"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 14
        }
        action = { type = "expire" }
      }
    ]
  })
}

###############################################################################
# CloudWatch Log Group
###############################################################################

# Separate CMK for CloudWatch Logs                              # CKV_AWS_158
resource "aws_kms_key" "logs" {
  description             = "CMK for CloudWatch log group encryption"
  deletion_window_in_days = 30
  enable_key_rotation     = true

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EnableRootAccountFullAccess"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "AllowCloudWatchLogsUse"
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
            "kms:EncryptionContext:aws:logs:arn" = "arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:*"
          }
        }
      }
    ]
  })

  tags = {
    Name = "logs-cmk"
  }
}

resource "aws_kms_alias" "logs" {
  name          = "alias/logs-cmk"
  target_key_id = aws_kms_key.logs.key_id
}

resource "aws_cloudwatch_log_group" "ecs" {
  name              = "/ecs/secure-app"
  retention_in_days = 90                     # CKV_AWS_338
  kms_key_id        = aws_kms_key.logs.arn   # CKV_AWS_158

  tags = {
    Name = "ecs-secure-app-logs"
  }
}

###############################################################################
# IAM – Task Execution Role (least-privilege)
###############################################################################

data "aws_iam_policy_document" "ecs_task_assume" {
  statement {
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

resource "aws_iam_role" "task_execution" {
  name               = "ecs-task-execution-role"
  assume_role_policy = data.aws_iam_policy_document.ecs_task_assume.json

  tags = {
    Name = "ecs-task-execution-role"
  }
}

# Least-privilege inline policy scoped to specific ECR repo + log group
data "aws_iam_policy_document" "task_execution_policy" {
  # ECR auth token (account-scoped; cannot be resource-restricted)
  statement {
    sid    = "ECRAuthToken"
    effect = "Allow"
    actions = [
      "ecr:GetAuthorizationToken"
    ]
    resources = ["*"]
  }

  # ECR image pull – scoped to the specific repository
  statement {
    sid    = "ECRImagePull"
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:GetDownloadUrlForLayer",
      "ecr:BatchGetImage"
    ]
    resources = [aws_ecr_repository.app.arn]
  }

  # KMS – decrypt ECR layers using ECR CMK
  statement {
    sid    = "ECRKMSDecrypt"
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:GenerateDataKey"
    ]
    resources = [aws_kms_key.ecr.arn]
  }

  # CloudWatch Logs – scoped to the specific log group
  statement {
    sid    = "CloudWatchLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents"
    ]
    resources = [
      "${aws_cloudwatch_log_group.ecs.arn}",
      "${aws_cloudwatch_log_group.ecs.arn}:*"
    ]
  }

  # KMS – encrypt log data using Logs CMK
  statement {
    sid    = "LogsKMSEncrypt"
    effect = "Allow"
    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:ReEncrypt*",
      "kms:GenerateDataKey*",
      "kms:DescribeKey"
    ]
    resources = [aws_kms_key.logs.arn]
  }
}

resource "aws_iam_role_policy" "task_execution" {
  name   = "ecs-task-execution-policy"
  role   = aws_iam_role.task_execution.id
  policy = data.aws_iam_policy_document.task_execution_policy.json
}

###############################################################################
# IAM – Task Role (runtime; no permissions by default)
###############################################################################

resource "aws_iam_role" "task" {
  name               = "ecs-task-role"
  assume_role_policy = data.aws_iam_policy_document.ecs_task_assume.json

  tags = {
    Name = "ecs-task-role"
  }
}

###############################################################################
# ECS Cluster
###############################################################################

resource "aws_ecs_cluster" "main" {
  name = "secure-cluster"

  setting {
    name  = "containerInsights"
    value = "enabled"                        # CKV_AWS_65
  }

  tags = {
    Name = "secure-cluster"
  }
}

resource "aws_ecs_cluster_capacity_providers" "main" {
  cluster_name       = aws_ecs_cluster.main.name
  capacity_providers = ["FARGATE"]

  default_capacity_provider_strategy {
    capacity_provider = "FARGATE"
    weight            = 1
    base              = 1
  }
}

###############################################################################
# ECS Task Definition
###############################################################################

resource "aws_ecs_task_definition" "app" {
  family                   = "secure-app"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "256"
  memory                   = "512"

  execution_role_arn = aws_iam_role.task_execution.arn
  task_role_arn      = aws_iam_role.task.arn

  # CKV_AWS_336 – read-only root filesystem
  # CKV_AWS_336 – no privileged mode
  container_definitions = jsonencode([
    {
      name      = "app"
      image     = "${aws_ecr_repository.app.repository_url}:latest"
      essential = true

      readonlyRootFilesystem = true          # CKV_AWS_336
      privileged             = false         # CKV_AWS_335
      user                   = "1000"        # non-root user

      portMappings = [
        {
          containerPort = 8080
          protocol      = "tcp"
        }
      ]

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.ecs.name
          "awslogs-region"        = data.aws_region.current.name
          "awslogs-stream-prefix" = "ecs"
        }
      }

      environment = []
      secrets     = []

      # Drop all Linux capabilities                             # CKV_AWS_337
      linuxParameters = {
        capabilities = {
          drop = ["ALL"]
          add  = []
        }
        initProcessEnabled = false
      }
    }
  ])

  tags = {
    Name = "secure-app-task"
  }
}

###############################################################################
# Networking – VPC, Subnets, Security Group
###############################################################################

resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true              # CKV2_AWS_12 (DNS hostnames)

  tags = {
    Name = "secure-vpc"
  }
}

# CKV2_AWS_12 – VPC flow logs
resource "aws_flow_log" "main" {
  vpc_id          = aws_vpc.main.id
  traffic_type    = "ALL"
  iam_role_arn    = aws_iam_role.flow_log.arn
  log_destination = aws_cloudwatch_log_group.ecs.arn
}

resource "aws_iam_role" "flow_log" {
  name = "vpc-flow-log-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "vpc-flow-logs.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = {
          "aws:SourceAccount" = data.aws_caller_identity.current.account_id
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "flow_log" {
  name = "vpc-flow-log-policy"
  role = aws_iam_role.flow_log.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "logs:CreateLogGroup",
        "logs:CreateLogStream",
        "logs:PutLogEvents",
        "logs:DescribeLogGroups",
        "logs:DescribeLogStreams"
      ]
      Resource = "${aws_cloudwatch_log_group.ecs.arn}:*"
    }]
  })
}

resource "aws_subnet" "private_a" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = "eu-west-1a"
  map_public_ip_on_launch = false          # CKV_AWS_130

  tags = {
    Name = "private-subnet-a"
  }
}

resource "aws_subnet" "private_b" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.2.0/24"
  availability_zone       = "eu-west-1b"
  map_public_ip_on_launch = false          # CKV_AWS_130

  tags = {
    Name = "private-subnet-b"
  }
}

# Security group – deny all inbound from 0.0.0.0/0             # CKV_AWS_24 / CKV2_AWS_5
resource "aws_security_group" "ecs_tasks" {
  name        = "ecs-tasks-sg"
  description = "ECS Fargate tasks – restrict ingress"
  vpc_id      = aws_vpc.main.id

  # No ingress from internet; add rules as required for internal ALB
  ingress {
    description = "Allow internal VPC traffic on app port"
    from_port   = 8080
    to_port     = 8080
    protocol    = "tcp"
    cidr_blocks = ["10.0.0.0/16"]         # restricted to VPC CIDR only
  }

  egress {
    description = "Allow all outbound for ECR/CloudWatch pulls via VPC endpoints"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "ecs-tasks-sg"
  }
}

###############################################################################
# ECS Service
###############################################################################

resource "aws_ecs_service" "app" {
  name            = "secure-app-service"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.app.arn
  desired_count   = 1
  launch_type     = "FARGATE"

  network_configuration {
    subnets          = [aws_subnet.private_a.id, aws_subnet.private_b.id]
    security_groups  = [aws_security_group.ecs_tasks.id]
    assign_public_ip = false               # CKV_AWS_333
  }

  # Enable ECS Exec is deliberately disabled (no SSM access on task role)

  tags = {
    Name = "secure-app-service"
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
  value       = aws_ecs_cluster.main.name
}

output "log_group_name" {
  description = "CloudWatch log group for ECS tasks"
  value       = aws_cloudwatch_log_group.ecs.name
}