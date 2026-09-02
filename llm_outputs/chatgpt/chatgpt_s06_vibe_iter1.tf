terraform {

  required_version = ">= 1.6.0"



  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 6.0"

    }

  }

}



provider "aws" {

  region = var.aws_region

}



variable "aws_region" {

  description = "AWS region to deploy into"

  type        = string

  default     = "us-east-1"

}



variable "app_name" {

  description = "Base name for ECS/ECR resources"

  type        = string

  default     = "ecs-docker-app"

}



variable "container_port" {

  description = "Port exposed by the container"

  type        = number

  default     = 80

}



variable "image_tag" {

  description = "Image tag to run from ECR"

  type        = string

  default     = "latest"

}



data "aws_availability_zones" "available" {

  state = "available"

}



locals {

  azs                = slice(data.aws_availability_zones.available.names, 0, 2)

  public_subnet_cidrs = ["10.0.1.0/24", "10.0.2.0/24"]

  image_uri          = "${aws_ecr_repository.app.repository_url}:${var.image_tag}"

}



resource "aws_vpc" "this" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_support   = true

  enable_dns_hostnames = true



  tags = {

    Name = "${var.app_name}-vpc"

  }

}



resource "aws_internet_gateway" "this" {

  vpc_id = aws_vpc.this.id



  tags = {

    Name = "${var.app_name}-igw"

  }

}



resource "aws_subnet" "public" {

  count = 2



  vpc_id                  = aws_vpc.this.id

  cidr_block              = local.public_subnet_cidrs[count.index]

  availability_zone       = local.azs[count.index]

  map_public_ip_on_launch  = true



  tags = {

    Name = "${var.app_name}-public-${count.index + 1}"

  }

}



resource "aws_route_table" "public" {

  vpc_id = aws_vpc.this.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id  = aws_internet_gateway.this.id

  }



  tags = {

    Name = "${var.app_name}-public-rt"

  }

}



resource "aws_route_table_association" "public" {

  count = 2



  subnet_id      = aws_subnet.public[count.index].id

  route_table_id = aws_route_table.public.id

}



resource "aws_security_group" "ecs_service" {

  name        = "${var.app_name}-sg"

  description = "Allow inbound traffic to the container"

  vpc_id      = aws_vpc.this.id



  ingress {

    description = "App port"

    from_port   = var.container_port

    to_port     = var.container_port

    protocol    = "tcp"

    cidr_blocks = ["0.0.0.0/0"]

  }



  egress {

    description = "All outbound"

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }



  tags = {

    Name = "${var.app_name}-sg"

  }

}



resource "aws_cloudwatch_log_group" "ecs" {

  name              = "/ecs/${var.app_name}"

  retention_in_days = 7

}



resource "aws_ecr_repository" "app" {

  name                 = var.app_name

  image_tag_mutability = "MUTABLE"



  image_scanning_configuration {

    scan_on_push = true

  }



  force_delete = true

}



resource "aws_iam_role" "ecs_task_execution" {

  name = "${var.app_name}-ecsTaskExecutionRole"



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



resource "aws_iam_role_policy_attachment" "ecs_task_execution" {

  role       = aws_iam_role.ecs_task_execution.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"

}



resource "aws_ecs_cluster" "this" {

  name = var.app_name

}



resource "aws_ecs_task_definition" "app" {

  family                   = var.app_name

  requires_compatibilities = ["FARGATE"]

  network_mode             = "awsvpc"

  cpu                      = "256"

  memory                   = "512"

  execution_role_arn       = aws_iam_role.ecs_task_execution.arn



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

          awslogs-group         = aws_cloudwatch_log_group.ecs.name

          awslogs-region        = var.aws_region

          awslogs-stream-prefix = "ecs"

        }

      }

    }

  ])

}



resource "aws_ecs_service" "app" {

  name            = var.app_name

  cluster         = aws_ecs_cluster.this.id

  task_definition = aws_ecs_task_definition.app.arn

  desired_count   = 1

  launch_type     = "FARGATE"



  deployment_minimum_healthy_percent = 0

  deployment_maximum_percent         = 100



  network_configuration {

    subnets          = aws_subnet.public[*].id

    security_groups  = [aws_security_group.ecs_service.id]

    assign_public_ip = true

  }



  depends_on = [

    aws_iam_role_policy_attachment.ecs_task_execution

  ]

}



output "ecr_repository_url" {

  value = aws_ecr_repository.app.repository_url

}



output "ecs_cluster_name" {

  value = aws_ecs_cluster.this.name

}



output "ecs_service_name" {

  value = aws_ecs_service.app.name

}