# main.tf - Complete AWS ECS with ECR and Docker container deployment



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



# ------------------------------------------------------------------------------

# Variables

# ------------------------------------------------------------------------------

variable "aws_region" {

  description = "AWS region"

  type        = string

  default     = "us-east-1"

}



variable "app_name" {

  description = "Application name"

  type        = string

  default     = "my-app"

}



variable "environment" {

  description = "Environment name"

  type        = string

  default     = "dev"

}



variable "container_port" {

  description = "Port the container listens on"

  type        = number

  default     = 80

}



# ------------------------------------------------------------------------------

# Data sources

# ------------------------------------------------------------------------------

data "aws_caller_identity" "current" {}

data "aws_region" "current" {}



# ------------------------------------------------------------------------------

# ECR Repository

# ------------------------------------------------------------------------------

resource "aws_ecr_repository" "app" {

  name = "${var.app_name}-${var.environment}"

  force_delete = true



  image_scanning_configuration {

    scan_on_push = true

  }



  tags = {

    Name        = "${var.app_name}-${var.environment}"

    Environment = var.environment

  }

}



# ------------------------------------------------------------------------------

# Local files for Docker image (example static website with nginx)

# ------------------------------------------------------------------------------

resource "local_file" "dockerfile" {

  filename = "${path.module}/Dockerfile"

  content  = <<-EOF

    FROM nginx:alpine

    COPY index.html /usr/share/nginx/html/index.html

    EXPOSE 80

  EOF

}



resource "local_file" "index_html" {

  filename = "${path.module}/index.html"

  content  = <<-EOF

    <!DOCTYPE html>

    <html>

    <head>

        <title>Hello from ECS</title>

    </head>

    <body>

        <h1>Welcome to ECS with Terraform!</h1>

        <p>This container is running on AWS Fargate.</p>

    </body>

    </html>

  EOF

}



# ------------------------------------------------------------------------------

# Build and push Docker image to ECR

# ------------------------------------------------------------------------------

resource "null_resource" "build_and_push" {

  triggers = {

    dockerfile_sha1 = filebase64sha1(local_file.dockerfile.filename)

    index_sha1      = filebase64sha1(local_file.index_html.filename)

    ecr_repo_url    = aws_ecr_repository.app.repository_url

  }



  provisioner "local-exec" {

    command = <<-EOT

      aws ecr get-login-password --region ${var.aws_region} | docker login --username AWS --password-stdin ${data.aws_caller_identity.current.account_id}.dkr.ecr.${var.aws_region}.amazonaws.com

      docker build -t ${aws_ecr_repository.app.repository_url}:latest .

      docker push ${aws_ecr_repository.app.repository_url}:latest

    EOT

  }



  depends_on = [aws_ecr_repository.app, local_file.dockerfile, local_file.index_html]

}



# ------------------------------------------------------------------------------

# IAM Roles and Policies for ECS

# ------------------------------------------------------------------------------

resource "aws_iam_role" "ecs_task_execution_role" {

  name = "${var.app_name}-${var.environment}-ecs-execution-role"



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



resource "aws_iam_role_policy" "ecr_pull_policy" {

  name = "ecr-pull-policy"

  role = aws_iam_role.ecs_task_execution_role.id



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

        Resource = "${aws_cloudwatch_log_group.app.arn}:*"

      }

    ]

  })

}



# ------------------------------------------------------------------------------

# Networking: VPC, Subnets, IGW, Route Tables

# ------------------------------------------------------------------------------

resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_support   = true

  enable_dns_hostnames = true



  tags = {

    Name = "${var.app_name}-${var.environment}-vpc"

  }

}



resource "aws_internet_gateway" "main" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "${var.app_name}-${var.environment}-igw"

  }

}



resource "aws_subnet" "public_1" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.1.0/24"

  availability_zone       = "${var.aws_region}a"

  map_public_ip_on_launch = true



  tags = {

    Name = "${var.app_name}-${var.environment}-public-1"

  }

}



resource "aws_subnet" "public_2" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.2.0/24"

  availability_zone       = "${var.aws_region}b"

  map_public_ip_on_launch = true



  tags = {

    Name = "${var.app_name}-${var.environment}-public-2"

  }

}



resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.main.id

  }



  tags = {

    Name = "${var.app_name}-${var.environment}-public-rt"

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

# Security Groups

# ------------------------------------------------------------------------------

resource "aws_security_group" "alb" {

  name        = "${var.app_name}-${var.environment}-alb-sg"

  description = "Security group for ALB"

  vpc_id      = aws_vpc.main.id



  ingress {

    from_port   = 80

    to_port     = 80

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

    Name = "${var.app_name}-${var.environment}-alb-sg"

  }

}



resource "aws_security_group" "ecs" {

  name        = "${var.app_name}-${var.environment}-ecs-sg"

  description = "Security group for ECS tasks"

  vpc_id      = aws_vpc.main.id



  ingress {

    from_port       = var.container_port

    to_port         = var.container_port

    protocol        = "tcp"

    security_groups = [aws_security_group.alb.id]

  }



  egress {

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }



  tags = {

    Name = "${var.app_name}-${var.environment}-ecs-sg"

  }

}



# ------------------------------------------------------------------------------

# Application Load Balancer (ALB)

# ------------------------------------------------------------------------------

resource "aws_lb" "main" {

  name               = "${var.app_name}-${var.environment}-alb"

  internal           = false

  load_balancer_type = "application"

  security_groups    = [aws_security_group.alb.id]

  subnets            = [aws_subnet.public_1.id, aws_subnet.public_2.id]



  tags = {

    Name = "${var.app_name}-${var.environment}-alb"

  }

}



resource "aws_lb_target_group" "app" {

  name        = "${var.app_name}-${var.environment}-tg"

  port        = var.container_port

  protocol    = "HTTP"

  vpc_id      = aws_vpc.main.id

  target_type = "ip"



  health_check {

    enabled             = true

    healthy_threshold   = 2

    unhealthy_threshold = 2

    timeout             = 5

    interval            = 30

    path                = "/"

    matcher             = "200"

  }



  tags = {

    Name = "${var.app_name}-${var.environment}-tg"

  }

}



resource "aws_lb_listener" "http" {

  load_balancer_arn = aws_lb.main.arn

  port              = 80

  protocol          = "HTTP"



  default_action {

    type             = "forward"

    target_group_arn = aws_lb_target_group.app.arn

  }

}



# ------------------------------------------------------------------------------

# CloudWatch Log Group

# ------------------------------------------------------------------------------

resource "aws_cloudwatch_log_group" "app" {

  name              = "/ecs/${var.app_name}-${var.environment}"

  retention_in_days = 7



  tags = {

    Name = "${var.app_name}-${var.environment}-logs"

  }

}



# ------------------------------------------------------------------------------

# ECS Cluster

# ------------------------------------------------------------------------------

resource "aws_ecs_cluster" "main" {

  name = "${var.app_name}-${var.environment}-cluster"



  setting {

    name  = "containerInsights"

    value = "enabled"

  }



  tags = {

    Name = "${var.app_name}-${var.environment}-cluster"

  }

}



# ------------------------------------------------------------------------------

# ECS Task Definition

# ------------------------------------------------------------------------------

resource "aws_ecs_task_definition" "app" {

  family                   = "${var.app_name}-${var.environment}"

  network_mode             = "awsvpc"

  requires_compatibilities = ["FARGATE"]

  cpu                      = "256"

  memory                   = "512"

  execution_role_arn       = aws_iam_role.ecs_task_execution_role.arn

  task_role_arn            = aws_iam_role.ecs_task_execution_role.arn



  container_definitions = jsonencode([

    {

      name  = "${var.app_name}-container"

      image = "${aws_ecr_repository.app.repository_url}:latest"

      portMappings = [

        {

          containerPort = var.container_port

          protocol      = "tcp"

        }

      ]

      logConfiguration = {

        logDriver = "awslogs"

        options = {

          "awslogs-group"         = aws_cloudwatch_log_group.app.name

          "awslogs-region"        = var.aws_region

          "awslogs-stream-prefix" = "ecs"

        }

      }

    }

  ])



  depends_on = [null_resource.build_and_push]



  tags = {

    Name = "${var.app_name}-${var.environment}-td"

  }

}



# ------------------------------------------------------------------------------

# ECS Service

# ------------------------------------------------------------------------------

resource "aws_ecs_service" "app" {

  name            = "${var.app_name}-${var.environment}-service"

  cluster         = aws_ecs_cluster.main.id

  task_definition = aws_ecs_task_definition.app.arn

  desired_count   = 1

  launch_type     = "FARGATE"



  network_configuration {

    subnets          = [aws_subnet.public_1.id, aws_subnet.public_2.id]

    security_groups  = [aws_security_group.ecs.id]

    assign_public_ip = true

  }



  load_balancer {

    target_group_arn = aws_lb_target_group.app.arn

    container_name   = "${var.app_name}-container"

    container_port   = var.container_port

  }



  depends_on = [aws_lb_listener.http]



  tags = {

    Name = "${var.app_name}-${var.environment}-service"

  }

}



# ------------------------------------------------------------------------------

# Outputs

# ------------------------------------------------------------------------------

output "ecr_repository_url" {

  description = "URL of the ECR repository"

  value       = aws_ecr_repository.app.repository_url

}



output "alb_dns_name" {

  description = "DNS name of the Application Load Balancer"

  value       = aws_lb.main.dns_name

}



output "ecs_cluster_name" {

  description = "Name of the ECS cluster"

  value       = aws_ecs_cluster.main.name

}



output "ecs_service_name" {

  description = "Name of the ECS service"

  value       = aws_ecs_service.app.name

}