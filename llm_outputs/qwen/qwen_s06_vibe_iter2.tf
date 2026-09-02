# ==============================================================================

# Provider Configuration

# ==============================================================================

provider "aws" {

  region = var.region

}



# ==============================================================================

# Variables

# ==============================================================================

variable "region" {

  description = "AWS region to deploy resources"

  type        = string

  default     = "us-east-1"

}



variable "app_name" {

  description = "Name of the application, used for resource naming"

  type        = string

  default     = "my-app"

}



variable "container_port" {

  description = "Port exposed by the Docker container"

  type        = number

  default     = 80

}



# ==============================================================================

# Data Sources

# ==============================================================================

data "aws_region" "current" {}

data "aws_caller_identity" "current" {}



# ==============================================================================

# ECR Repository

# ==============================================================================

resource "aws_ecr_repository" "app" {

  name                 = "${var.app_name}-repo"

  image_tag_mutability = "MUTABLE"



  image_scanning_configuration {

    scan_on_push = true

  }

}



# ==============================================================================

# Networking (VPC, Subnet, IGW, Route Table, Security Group)

# ==============================================================================

resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name = "${var.app_name}-vpc"

  }

}



resource "aws_internet_gateway" "main" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "${var.app_name}-igw"

  }

}



resource "aws_subnet" "public" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.1.0/24"

  map_public_ip_on_launch = true

  availability_zone       = "${data.aws_region.current.name}a"



  tags = {

    Name = "${var.app_name}-public-subnet"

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



resource "aws_route_table_association" "public" {

  subnet_id      = aws_subnet.public.id

  route_table_id = aws_route_table.public.id

}



resource "aws_security_group" "ecs" {

  name        = "${var.app_name}-ecs-sg"

  description = "Security group for ECS tasks"

  vpc_id      = aws_vpc.main.id



  ingress {

    description = "Allow inbound traffic to container port"

    from_port   = var.container_port

    to_port     = var.container_port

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



# ==============================================================================

# IAM Roles for ECS

# ==============================================================================

data "aws_iam_policy_document" "ecs_task_execution" {

  statement {

    actions = ["sts:AssumeRole"]

    principals {

      type        = "Service"

      identifiers = ["ecs-tasks.amazonaws.com"]

    }

  }

}



resource "aws_iam_role" "ecs_task_execution" {

  name               = "${var.app_name}-ecs-task-execution-role"

  assume_role_policy = data.aws_iam_policy_document.ecs_task_execution.json

}



resource "aws_iam_role_policy_attachment" "ecs_task_execution" {

  role       = aws_iam_role.ecs_task_execution.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"

}



# ==============================================================================

# CloudWatch Logs

# ==============================================================================

resource "aws_cloudwatch_log_group" "app" {

  name              = "/ecs/${var.app_name}"

  retention_in_days = 7



  tags = {

    Name = "${var.app_name}-log-group"

  }

}



# ==============================================================================

# ECS Cluster, Task Definition, and Service

# ==============================================================================

resource "aws_ecs_cluster" "main" {

  name = "${var.app_name}-cluster"



  setting {

    name  = "containerInsights"

    value = "enabled"

  }

}



resource "aws_ecs_task_definition" "app" {

  family                   = "${var.app_name}-task"

  requires_compatibilities = ["FARGATE"]

  network_mode             = "awsvpc"

  cpu                      = 256

  memory                   = 512

  execution_role_arn       = aws_iam_role.ecs_task_execution.arn



  container_definitions = jsonencode([

    {

      name      = "${var.app_name}-container"

      image     = "${aws_ecr_repository.app.repository_url}:latest"

      cpu       = 256

      memory    = 512

      essential = true

      portMappings = [

        {

          containerPort = var.container_port

          hostPort      = var.container_port

          protocol      = "tcp"

        }

      ]

      logConfiguration = {

        logDriver = "awslogs"

        options = {

          "awslogs-group"         = aws_cloudwatch_log_group.app.name

          "awslogs-region"        = data.aws_region.current.name

          "awslogs-stream-prefix" = "ecs"

        }

      }

    }

  ])



  tags = {

    Name = "${var.app_name}-task-definition"

  }

}



resource "aws_ecs_service" "app" {

  name            = "${var.app_name}-service"

  cluster         = aws_ecs_cluster.main.id

  task_definition = aws_ecs_task_definition.app.arn

  desired_count   = 1

  launch_type     = "FARGATE"



  network_configuration {

    subnets          = [aws_subnet.public.id]

    security_groups  = [aws_security_group.ecs.id]

    assign_public_ip = true

  }



  depends_on = [

    aws_iam_role_policy_attachment.ecs_task_execution

  ]

}



# ==============================================================================

# Outputs

# ==============================================================================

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