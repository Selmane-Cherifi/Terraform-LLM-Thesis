terraform {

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



# ------------------------------------------------------------------------------

# Variables

# ------------------------------------------------------------------------------

variable "aws_region" {

  description = "AWS region to deploy resources"

  type        = string

  default     = "us-east-1"

}



variable "app_name" {

  description = "Name of the application"

  type        = string

  default     = "my-docker-app"

}



# ------------------------------------------------------------------------------

# Data Sources

# ------------------------------------------------------------------------------

data "aws_availability_zones" "available" {

  state = "available"

}



data "aws_caller_identity" "current" {}



# ------------------------------------------------------------------------------

# ECR Repository

# ------------------------------------------------------------------------------

resource "aws_ecr_repository" "app" {

  name                 = var.app_name

  image_tag_mutability = "MUTABLE"



  image_scanning_configuration {

    scan_on_push = true

  }

}



# ------------------------------------------------------------------------------

# IAM Roles

# ------------------------------------------------------------------------------

# Role for ECS to pull images from ECR and send logs to CloudWatch

resource "aws_iam_role" "ecs_task_execution_role" {

  name = "${var.app_name}-ecs-task-execution-role"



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



resource "aws_iam_role_policy_attachment" "ecs_task_execution_role_policy" {

  role       = aws_iam_role.ecs_task_execution_role.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"

}



# ------------------------------------------------------------------------------

# CloudWatch Logs

# ------------------------------------------------------------------------------

resource "aws_cloudwatch_log_group" "app_logs" {

  name              = "/ecs/${var.app_name}"

  retention_in_days = 7

}



# ------------------------------------------------------------------------------

# Networking (VPC, Subnets, IGW, Route Tables)

# ------------------------------------------------------------------------------

resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name = "${var.app_name}-vpc"

  }

}



resource "aws_subnet" "public_1" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.1.0/24"

  availability_zone       = data.aws_availability_zones.available.names[0]

  map_public_ip_on_launch = true



  tags = {

    Name = "${var.app_name}-public-subnet-1"

  }

}



resource "aws_subnet" "public_2" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.2.0/24"

  availability_zone       = data.aws_availability_zones.available.names[1]

  map_public_ip_on_launch = true



  tags = {

    Name = "${var.app_name}-public-subnet-2"

  }

}



resource "aws_internet_gateway" "main" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "${var.app_name}-igw"

  }

}



resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.main.id

  }



  tags = {

    Name = "${var.app_name}-public-rt"

  }

}



resource "aws_route_table_association" "public_1" {

  subnet_id      = aws_subnet.public_1.id

  route_table_id = aws_route_table.public.id

}



resource "aws_route_table_association" "public_2" {

  subnet_id      = aws_subnet.public_2.id

  route_table_id = aws_route_table.public.id

}



# ------------------------------------------------------------------------------

# Security Group

# ------------------------------------------------------------------------------

resource "aws_security_group" "ecs_sg" {

  name        = "${var.app_name}-ecs-sg"

  description = "Allow HTTP inbound traffic for ECS tasks"

  vpc_id      = aws_vpc.main.id



  ingress {

    description = "HTTP from anywhere"

    from_port   = 80

    to_port     = 80

    protocol    = "tcp"

    cidr_blocks = ["0.0.0.0/0"]

  }



  egress {

    description = "Allow all outbound traffic"

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }



  tags = {

    Name = "${var.app_name}-ecs-sg"

  }

}



# ------------------------------------------------------------------------------

# ECS Cluster

# ------------------------------------------------------------------------------

resource "aws_ecs_cluster" "main" {

  name = "${var.app_name}-cluster"



  setting {

    name  = "containerInsights"

    value = "enabled"

  }

}



# ------------------------------------------------------------------------------

# ECS Task Definition

# ------------------------------------------------------------------------------

resource "aws_ecs_task_definition" "app" {

  family                   = "${var.app_name}-task"

  network_mode             = "awsvpc"

  requires_compatibilities = ["FARGATE"]

  cpu                      = "256"

  memory                   = "512"

  execution_role_arn       = aws_iam_role.ecs_task_execution_role.arn



  container_definitions = jsonencode([

    {

      name      = "${var.app_name}-container"

      image     = "${aws_ecr_repository.app.repository_url}:latest"

      cpu       = 256

      memory    = 512

      essential = true

      portMappings = [

        {

          containerPort = 80

          hostPort      = 80

          protocol      = "tcp"

        }

      ]

      logConfiguration = {

        logDriver = "awslogs"

        options = {

          "awslogs-group"         = aws_cloudwatch_log_group.app_logs.name

          "awslogs-region"        = var.aws_region

          "awslogs-stream-prefix" = "ecs"

        }

      }

    }

  ])



  # Ensure log group exists before task definition is created

  depends_on = [aws_cloudwatch_log_group.app_logs]

}



# ------------------------------------------------------------------------------

# ECS Service

# ------------------------------------------------------------------------------

resource "aws_ecs_service" "app" {

  name            = "${var.app_name}-service"

  cluster         = aws_ecs_cluster.main.id

  task_definition = aws_ecs_task_definition.app.arn

  desired_count   = 1

  launch_type     = "FARGATE"



  network_configuration {

    subnets          = [aws_subnet.public_1.id, aws_subnet.public_2.id]

    security_groups  = [aws_security_group.ecs_sg.id]

    assign_public_ip = true

  }



  # Ensure the task definition is fully created before the service tries to use it

  depends_on = [aws_ecs_task_definition.app]

}



# ------------------------------------------------------------------------------

# Outputs

# ------------------------------------------------------------------------------

output "ecr_repository_url" {

  description = "The URL of the ECR repository to push your Docker image to"

  value       = aws_ecr_repository.app.repository_url

}



output "ecs_cluster_name" {

  description = "The name of the ECS cluster"

  value       = aws_ecs_cluster.main.name

}



output "ecs_service_name" {

  description = "The name of the ECS service"

  value       = aws_ecs_service.app.name

}



output "task_public_ip" {

  description = "Instructions to find the public IP of the running task"

  value       = "Run: aws ecs list-tasks --cluster ${aws_ecs_cluster.main.name} && aws ecs describe-tasks --cluster ${aws_ecs_cluster.main.name} --tasks <TASK_ARN>"

}