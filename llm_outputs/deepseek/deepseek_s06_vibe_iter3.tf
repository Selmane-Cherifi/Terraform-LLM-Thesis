# ------------------------------------------------------------------------------

# TERRAFORM CONFIGURATION

# ------------------------------------------------------------------------------

terraform {

  required_version = ">= 1.0"

  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

  }

}



# ------------------------------------------------------------------------------

# PROVIDER

# ------------------------------------------------------------------------------

provider "aws" {

  region = var.aws_region

}



# ------------------------------------------------------------------------------

# VARIABLES

# ------------------------------------------------------------------------------

variable "aws_region" {

  description = "AWS region"

  type        = string

  default     = "us-east-1"

}



variable "project_name" {

  description = "Project name used for resource naming"

  type        = string

  default     = "my-app"

}



variable "environment" {

  description = "Environment name (e.g., dev, staging, prod)"

  type        = string

  default     = "dev"

}



variable "container_port" {

  description = "Port the Docker container listens on"

  type        = number

  default     = 80

}



variable "image_tag" {

  description = "Docker image tag to use from ECR"

  type        = string

  default     = "latest"

}



# ------------------------------------------------------------------------------

# ECR REPOSITORY

# ------------------------------------------------------------------------------

resource "aws_ecr_repository" "app" {

  name = "${var.project_name}-${var.environment}"

  force_delete = true



  image_scanning_configuration {

    scan_on_push = true

  }



  tags = {

    Name        = "${var.project_name}-ecr-${var.environment}"

    Environment = var.environment

    Project     = var.project_name

  }

}



# ------------------------------------------------------------------------------

# NETWORKING (VPC, Subnets, IGW, Route Tables)

# ------------------------------------------------------------------------------

resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_support   = true

  enable_dns_hostnames = true



  tags = {

    Name        = "${var.project_name}-vpc-${var.environment}"

    Environment = var.environment

  }

}



resource "aws_subnet" "public_a" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.1.0/24"

  availability_zone       = "${var.aws_region}a"

  map_public_ip_on_launch = true



  tags = {

    Name        = "${var.project_name}-public-subnet-a-${var.environment}"

    Environment = var.environment

  }

}



resource "aws_subnet" "public_b" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.2.0/24"

  availability_zone       = "${var.aws_region}b"

  map_public_ip_on_launch = true



  tags = {

    Name        = "${var.project_name}-public-subnet-b-${var.environment}"

    Environment = var.environment

  }

}



resource "aws_internet_gateway" "igw" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name        = "${var.project_name}-igw-${var.environment}"

    Environment = var.environment

  }

}



resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.igw.id

  }



  tags = {

    Name        = "${var.project_name}-public-rt-${var.environment}"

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



# ------------------------------------------------------------------------------

# SECURITY GROUPS

# ------------------------------------------------------------------------------

# Security group for the Application Load Balancer

resource "aws_security_group" "alb" {

  name        = "${var.project_name}-alb-sg-${var.environment}"

  description = "Security group for ALB"

  vpc_id      = aws_vpc.main.id



  ingress {

    description = "HTTP from anywhere"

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

    Name        = "${var.project_name}-alb-sg-${var.environment}"

    Environment = var.environment

  }

}



# Security group for ECS tasks (Fargate containers)

resource "aws_security_group" "ecs_tasks" {

  name        = "${var.project_name}-ecs-tasks-sg-${var.environment}"

  description = "Security group for ECS tasks"

  vpc_id      = aws_vpc.main.id



  ingress {

    description     = "HTTP from ALB"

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

    Name        = "${var.project_name}-ecs-tasks-sg-${var.environment}"

    Environment = var.environment

  }

}



# ------------------------------------------------------------------------------

# APPLICATION LOAD BALANCER

# ------------------------------------------------------------------------------

resource "aws_lb" "main" {

  name               = "${var.project_name}-alb-${var.environment}"

  internal           = false

  load_balancer_type = "application"

  security_groups    = [aws_security_group.alb.id]

  subnets            = [aws_subnet.public_a.id, aws_subnet.public_b.id]



  tags = {

    Name        = "${var.project_name}-alb-${var.environment}"

    Environment = var.environment

  }

}



resource "aws_lb_target_group" "app" {

  name        = "${var.project_name}-tg-${var.environment}"

  port        = var.container_port

  protocol    = "HTTP"

  vpc_id      = aws_vpc.main.id

  target_type = "ip"



  health_check {

    healthy_threshold   = 2

    unhealthy_threshold = 2

    timeout             = 5

    interval            = 30

    path                = "/"

    matcher             = "200"

  }



  tags = {

    Name        = "${var.project_name}-tg-${var.environment}"

    Environment = var.environment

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

# IAM ROLES & POLICIES

# ------------------------------------------------------------------------------

# ECS Task Execution Role (allows ECS to pull images and write logs)

resource "aws_iam_role" "ecs_execution_role" {

  name = "${var.project_name}-ecs-execution-role-${var.environment}"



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

    Name        = "${var.project_name}-execution-role-${var.environment}"

    Environment = var.environment

  }

}



resource "aws_iam_role_policy_attachment" "ecs_execution_role_policy" {

  role       = aws_iam_role.ecs_execution_role.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"

}



# Additional policy to allow pulling from ECR (included in the above policy, but explicit for clarity)

resource "aws_iam_role_policy_attachment" "ecs_execution_role_ecr" {

  role       = aws_iam_role.ecs_execution_role.name

  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"

}



# ECS Task Role (permissions for the container itself - minimal for this example)

resource "aws_iam_role" "ecs_task_role" {

  name = "${var.project_name}-ecs-task-role-${var.environment}"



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

    Name        = "${var.project_name}-task-role-${var.environment}"

    Environment = var.environment

  }

}



# ------------------------------------------------------------------------------

# ECS CLUSTER & TASK DEFINITION

# ------------------------------------------------------------------------------

resource "aws_ecs_cluster" "main" {

  name = "${var.project_name}-cluster-${var.environment}"



  setting {

    name  = "containerInsights"

    value = "enabled"

  }



  tags = {

    Name        = "${var.project_name}-cluster-${var.environment}"

    Environment = var.environment

  }

}



resource "aws_ecs_task_definition" "app" {

  family                   = "${var.project_name}-task-${var.environment}"

  network_mode             = "awsvpc"

  requires_compatibilities = ["FARGATE"]

  cpu                      = "256"

  memory                   = "512"

  execution_role_arn       = aws_iam_role.ecs_execution_role.arn

  task_role_arn            = aws_iam_role.ecs_task_role.arn



  container_definitions = jsonencode([

    {

      name  = "${var.project_name}-container-${var.environment}"

      image = "${aws_ecr_repository.app.repository_url}:${var.image_tag}"

      portMappings = [

        {

          containerPort = var.container_port

          hostPort      = var.container_port

          protocol      = "tcp"

        }

      ]

      environment = [

        {

          name  = "ENVIRONMENT"

          value = var.environment

        }

      ]

      logConfiguration = {

        logDriver = "awslogs"

        options = {

          "awslogs-group"         = "/ecs/${var.project_name}-${var.environment}"

          "awslogs-region"        = var.aws_region

          "awslogs-stream-prefix" = "ecs"

        }

      }

    }

  ])



  tags = {

    Name        = "${var.project_name}-taskdef-${var.environment}"

    Environment = var.environment

  }

}



# CloudWatch Log Group for ECS tasks

resource "aws_cloudwatch_log_group" "ecs" {

  name = "/ecs/${var.project_name}-${var.environment}"



  retention_in_days = 30



  tags = {

    Name        = "${var.project_name}-logs-${var.environment}"

    Environment = var.environment

  }

}



# ------------------------------------------------------------------------------

# ECS SERVICE

# ------------------------------------------------------------------------------

resource "aws_ecs_service" "app" {

  name            = "${var.project_name}-service-${var.environment}"

  cluster         = aws_ecs_cluster.main.id

  task_definition = aws_ecs_task_definition.app.arn

  desired_count   = 1

  launch_type     = "FARGATE"



  network_configuration {

    subnets          = [aws_subnet.public_a.id, aws_subnet.public_b.id]

    security_groups  = [aws_security_group.ecs_tasks.id]

    assign_public_ip = true  # Required for tasks in public subnets to pull images

  }



  load_balancer {

    target_group_arn = aws_lb_target_group.app.arn

    container_name   = "${var.project_name}-container-${var.environment}"

    container_port   = var.container_port

  }



  depends_on = [aws_lb_listener.http]



  tags = {

    Name        = "${var.project_name}-service-${var.environment}"

    Environment = var.environment

  }

}



# ------------------------------------------------------------------------------

# OUTPUTS

# ------------------------------------------------------------------------------

output "ecr_repository_url" {

  description = "URL of the ECR repository"

  value       = aws_ecr_repository.app.repository_url

}



output "ecs_cluster_name" {

  description = "Name of the ECS cluster"

  value       = aws_ecs_cluster.main.name

}



output "ecs_service_name" {

  description = "Name of the ECS service"

  value       = aws_ecs_service.app.name

}



output "alb_dns_name" {

  description = "DNS name of the Application Load Balancer"

  value       = aws_lb.main.dns_name

}



output "task_definition_arn" {

  description = "ARN of the ECS task definition"

  value       = aws_ecs_task_definition.app.arn

}