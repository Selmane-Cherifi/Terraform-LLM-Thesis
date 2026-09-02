# ----------------------------------------------------------------------

# Terraform configuration for AWS ECS with Fargate and ECR

# This template creates:

# - An ECR repository to store the Docker image

# - A VPC with public subnets for the ECS service

# - Security group to allow access to the container

# - ECS cluster (Fargate)

# - Task definition and service to run the container

# - Required IAM roles and CloudWatch log group

# ----------------------------------------------------------------------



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

  region = var.aws_region

}



# ----------------------------------------------------------------------

# Variables

# ----------------------------------------------------------------------

variable "aws_region" {

  description = "AWS region"

  type        = string

  default     = "us-east-1"

}



variable "app_name" {

  description = "Name of the application"

  type        = string

  default     = "my-app"

}



variable "environment" {

  description = "Environment (e.g., dev, staging, prod)"

  type        = string

  default     = "dev"

}



variable "container_port" {

  description = "Port on which the container listens"

  type        = number

  default     = 80

}



variable "desired_count" {

  description = "Number of ECS service tasks to run"

  type        = number

  default     = 1

}



variable "image_tag" {

  description = "Tag of the Docker image stored in ECR"

  type        = string

  default     = "latest"

}



# ----------------------------------------------------------------------

# ECR Repository

# ----------------------------------------------------------------------

resource "aws_ecr_repository" "this" {

  name = "${var.app_name}-${var.environment}"

  force_delete = true



  image_scanning_configuration {

    scan_on_push = true

  }



  tags = {

    Name        = "${var.app_name}-ecr"

    Environment = var.environment

  }

}



# ----------------------------------------------------------------------

# Networking: VPC, Subnets, IGW, Route Table

# ----------------------------------------------------------------------

resource "aws_vpc" "this" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_support   = true

  enable_dns_hostnames = true



  tags = {

    Name        = "${var.app_name}-vpc"

    Environment = var.environment

  }

}



resource "aws_internet_gateway" "this" {

  vpc_id = aws_vpc.this.id



  tags = {

    Name        = "${var.app_name}-igw"

    Environment = var.environment

  }

}



resource "aws_subnet" "public_a" {

  vpc_id                  = aws_vpc.this.id

  cidr_block              = "10.0.1.0/24"

  availability_zone       = "${var.aws_region}a"

  map_public_ip_on_launch = true



  tags = {

    Name        = "${var.app_name}-subnet-a"

    Environment = var.environment

  }

}



resource "aws_subnet" "public_b" {

  vpc_id                  = aws_vpc.this.id

  cidr_block              = "10.0.2.0/24"

  availability_zone       = "${var.aws_region}b"

  map_public_ip_on_launch = true



  tags = {

    Name        = "${var.app_name}-subnet-b"

    Environment = var.environment

  }

}



resource "aws_route_table" "public" {

  vpc_id = aws_vpc.this.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.this.id

  }



  tags = {

    Name        = "${var.app_name}-rt-public"

    Environment = var.environment

  }

}



resource "aws_route_table_association" "public_a" {

  subnet_id      = aws_subnet.public_a.id

  route_table_id = aws_route_table.public.id

}



resource "aws_route_table_association" "public_b" {

  subnet_id      = aws_subnet.public_b.id

  route_table_id = aws_route_table.public.id

}



# ----------------------------------------------------------------------

# Security Group for ECS Tasks

# ----------------------------------------------------------------------

resource "aws_security_group" "ecs_tasks" {

  name        = "${var.app_name}-ecs-tasks-sg"

  description = "Allow inbound access to the container"

  vpc_id      = aws_vpc.this.id



  ingress {

    description = "Container port"

    from_port   = var.container_port

    to_port     = var.container_port

    protocol    = "tcp"

    cidr_blocks = ["0.0.0.0/0"]

  }



  egress {

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }



  tags = {

    Name        = "${var.app_name}-sg"

    Environment = var.environment

  }

}



# ----------------------------------------------------------------------

# CloudWatch Log Group

# ----------------------------------------------------------------------

resource "aws_cloudwatch_log_group" "ecs" {

  name = "/ecs/${var.app_name}-${var.environment}"

  retention_in_days = 30



  tags = {

    Name        = "${var.app_name}-logs"

    Environment = var.environment

  }

}



# ----------------------------------------------------------------------

# IAM Roles & Policies

# ----------------------------------------------------------------------

# Task Execution Role (allows ECS to pull images and write logs)

resource "aws_iam_role" "ecs_execution" {

  name = "${var.app_name}-${var.environment}-execution-role"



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

    Name        = "${var.app_name}-execution-role"

    Environment = var.environment

  }

}



resource "aws_iam_role_policy_attachment" "ecs_execution_policy" {

  role       = aws_iam_role.ecs_execution.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"

}



# Additional inline policy for ECR (though already covered, added for clarity)

resource "aws_iam_role_policy" "ecs_execution_ecr" {

  name = "ecr-pull"

  role = aws_iam_role.ecs_execution.id



  policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        Effect = "Allow"

        Action = [

          "ecr:GetAuthorizationToken",

          "ecr:BatchCheckLayerAvailability",

          "ecr:GetDownloadUrlForLayer",

          "ecr:BatchGetImage"

        ]

        Resource = "*"

      },

      {

        Effect = "Allow"

        Action = [

          "logs:CreateLogStream",

          "logs:PutLogEvents"

        ]

        Resource = "${aws_cloudwatch_log_group.ecs.arn}:*"

      }

    ]

  })

}



# Task Role (optional - permissions for the application container)

resource "aws_iam_role" "ecs_task" {

  name = "${var.app_name}-${var.environment}-task-role"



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

    Name        = "${var.app_name}-task-role"

    Environment = var.environment

  }

}



# ----------------------------------------------------------------------

# ECS Cluster

# ----------------------------------------------------------------------

resource "aws_ecs_cluster" "this" {

  name = "${var.app_name}-${var.environment}"



  setting {

    name  = "containerInsights"

    value = "enabled"

  }



  tags = {

    Name        = "${var.app_name}-cluster"

    Environment = var.environment

  }

}



# ----------------------------------------------------------------------

# ECS Task Definition

# ----------------------------------------------------------------------

resource "aws_ecs_task_definition" "this" {

  family                   = "${var.app_name}-${var.environment}"

  network_mode             = "awsvpc"

  requires_compatibilities = ["FARGATE"]

  cpu                      = "256"

  memory                   = "512"

  execution_role_arn       = aws_iam_role.ecs_execution.arn

  task_role_arn            = aws_iam_role.ecs_task.arn



  container_definitions = jsonencode([

    {

      name  = var.app_name

      image = "${aws_ecr_repository.this.repository_url}:${var.image_tag}"

      portMappings = [

        {

          containerPort = var.container_port

          protocol      = "tcp"

        }

      ]

      logConfiguration = {

        logDriver = "awslogs"

        options = {

          "awslogs-group"         = aws_cloudwatch_log_group.ecs.name

          "awslogs-region"        = var.aws_region

          "awslogs-stream-prefix" = "ecs"

        }

      }

    }

  ])



  tags = {

    Name        = "${var.app_name}-taskdef"

    Environment = var.environment

  }

}



# ----------------------------------------------------------------------

# ECS Service

# ----------------------------------------------------------------------

resource "aws_ecs_service" "this" {

  name            = "${var.app_name}-${var.environment}"

  cluster         = aws_ecs_cluster.this.id

  task_definition = aws_ecs_task_definition.this.arn

  desired_count   = var.desired_count

  launch_type     = "FARGATE"



  network_configuration {

    subnets          = [aws_subnet.public_a.id, aws_subnet.public_b.id]

    security_groups  = [aws_security_group.ecs_tasks.id]

    assign_public_ip = true

  }



  # Optional: enable service discovery or load balancer (not included for brevity)



  lifecycle {

    ignore_changes = [

      task_definition, # Allow updates via new task definition revisions

    ]

  }



  tags = {

    Name        = "${var.app_name}-service"

    Environment = var.environment

  }

}



# ----------------------------------------------------------------------

# Outputs

# ----------------------------------------------------------------------

output "ecr_repository_url" {

  description = "URL of the ECR repository"

  value       = aws_ecr_repository.this.repository_url

}



output "ecs_cluster_name" {

  description = "Name of the ECS cluster"

  value       = aws_ecs_cluster.this.name

}



output "ecs_service_name" {

  description = "Name of the ECS service"

  value       = aws_ecs_service.this.name

}



output "cloudwatch_log_group" {

  description = "CloudWatch log group name"

  value       = aws_cloudwatch_log_group.ecs.name

}



output "security_group_id" {

  description = "Security group ID attached to ECS tasks"

  value       = aws_security_group.ecs_tasks.id

}



output "vpc_id" {

  description = "VPC ID created for the ECS service"

  value       = aws_vpc.this.id

}