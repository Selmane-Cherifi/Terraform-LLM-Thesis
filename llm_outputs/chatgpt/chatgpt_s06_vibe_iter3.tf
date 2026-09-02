terraform {

  required_version = ">= 1.5.0"



  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = ">= 5.0"

    }

  }

}



provider "aws" {

  region = var.aws_region

}



############################

# Variables

############################



variable "aws_region" {

  description = "AWS region to deploy into"

  type        = string

  default     = "us-east-1"

}



variable "app_name" {

  description = "Application name prefix"

  type        = string

  default     = "example-app"

}



variable "container_image_tag" {

  description = "Image tag to run from ECR"

  type        = string

  default     = "latest"

}



variable "container_port" {

  description = "Port exposed by the container"

  type        = number

  default     = 80

}



variable "desired_count" {

  description = "Number of ECS tasks to run"

  type        = number

  default     = 1

}



variable "cpu" {

  description = "Fargate CPU units"

  type        = string

  default     = "256"

}



variable "memory" {

  description = "Fargate memory (MiB)"

  type        = string

  default     = "512"

}



############################

# Data sources

############################



data "aws_caller_identity" "current" {}



data "aws_availability_zones" "available" {

  state = "available"

}



data "aws_vpc" "default" {

  default = true

}



data "aws_subnets" "default" {

  filter {

    name   = "vpc-id"

    values = [data.aws_vpc.default.id]

  }

}



############################

# ECR repository

############################



resource "aws_ecr_repository" "app" {

  name                 = var.app_name

  image_tag_mutability  = "MUTABLE"

  force_delete         = true

  image_scanning_configuration {

    scan_on_push = true

  }

}



resource "aws_ecr_lifecycle_policy" "app" {

  repository = aws_ecr_repository.app.name



  policy = jsonencode({

    rules = [

      {

        rulePriority = 1

        description  = "Keep last 20 images"

        selection = {

          tagStatus   = "any"

          countType   = "imageCountMoreThan"

          countNumber = 20

        }

        action = {

          type = "expire"

        }

      }

    ]

  })

}



############################

# CloudWatch Logs

############################



resource "aws_cloudwatch_log_group" "app" {

  name              = "/ecs/${var.app_name}"

  retention_in_days = 30

}



############################

# IAM roles for ECS task

############################



data "aws_iam_policy_document" "task_assume_role" {

  statement {

    actions = ["sts:AssumeRole"]

    principals {

      type        = "Service"

      identifiers = ["ecs-tasks.amazonaws.com"]

    }

  }

}



resource "aws_iam_role" "task_execution" {

  name               = "${var.app_name}-task-execution"

  assume_role_policy = data.aws_iam_policy_document.task_assume_role.json

}



resource "aws_iam_role_policy_attachment" "task_execution" {

  role       = aws_iam_role.task_execution.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"

}



# Optional task role for the application container. Keep it empty by default.

resource "aws_iam_role" "task" {

  name               = "${var.app_name}-task"

  assume_role_policy = data.aws_iam_policy_document.task_assume_role.json

}



############################

# ECS Cluster

############################



resource "aws_ecs_cluster" "app" {

  name = var.app_name

}



############################

# Networking

############################



resource "aws_security_group" "ecs_service" {

  name        = "${var.app_name}-ecs-sg"

  description = "Allow inbound app traffic"

  vpc_id      = data.aws_vpc.default.id



  ingress {

    description = "App port"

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

}



############################

# ECS Task Definition

############################



locals {

  image_uri = "${aws_ecr_repository.app.repository_url}:${var.container_image_tag}"

}



resource "aws_ecs_task_definition" "app" {

  family                   = var.app_name

  requires_compatibilities = ["FARGATE"]

  network_mode             = "awsvpc"

  cpu                      = var.cpu

  memory                   = var.memory

  execution_role_arn       = aws_iam_role.task_execution.arn

  task_role_arn            = aws_iam_role.task.arn



  container_definitions = jsonencode([

    {

      name      = var.app_name

      image     = local.image_uri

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

          awslogs-group         = aws_cloudwatch_log_group.app.name

          awslogs-region        = var.aws_region

          awslogs-stream-prefix = "ecs"

        }

      }

    }

  ])

}



############################

# ECS Service

############################



resource "aws_ecs_service" "app" {

  name            = var.app_name

  cluster         = aws_ecs_cluster.app.id

  task_definition = aws_ecs_task_definition.app.arn

  desired_count   = var.desired_count

  launch_type     = "FARGATE"



  deployment_minimum_healthy_percent = 50

  deployment_maximum_percent         = 200

  enable_execute_command             = true



  network_configuration {

    subnets          = data.aws_subnets.default.ids

    security_groups  = [aws_security_group.ecs_service.id]

    assign_public_ip = true

  }



  lifecycle {

    ignore_changes = [task_definition]

  }

}



############################

# Outputs

############################



output "ecr_repository_url" {

  value = aws_ecr_repository.app.repository_url

}



output "ecs_cluster_name" {

  value = aws_ecs_cluster.app.name

}



output "ecs_service_name" {

  value = aws_ecs_service.app.name

}



output "task_definition_family" {

  value = aws_ecs_task_definition.app.family

}



output "image_uri" {

  value = local.image_uri

}