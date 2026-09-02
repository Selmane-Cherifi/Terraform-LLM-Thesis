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



#####################

# Variables

#####################



variable "aws_region" {

  description = "AWS region to deploy into"

  type        = string

  default     = "us-east-1"

}



variable "project_name" {

  description = "Prefix used for resource naming"

  type        = string

  default     = "ecs-docker-app"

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

  description = "Fargate task CPU units"

  type        = string

  default     = "256"

}



variable "memory" {

  description = "Fargate task memory (MiB)"

  type        = string

  default     = "512"

}



variable "image_tag" {

  description = "ECR image tag to deploy"

  type        = string

  default     = "latest"

}



#####################

# Networking

#####################



data "aws_availability_zones" "available" {

  state = "available"

}



resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_support   = true

  enable_dns_hostnames = true



  tags = {

    Name = "${var.project_name}-vpc"

  }

}



resource "aws_internet_gateway" "main" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "${var.project_name}-igw"

  }

}



resource "aws_subnet" "public" {

  count = 2



  vpc_id                  = aws_vpc.main.id

  cidr_block              = cidrsubnet(aws_vpc.main.cidr_block, 8, count.index)

  availability_zone       = data.aws_availability_zones.available.names[count.index]

  map_public_ip_on_launch = true



  tags = {

    Name = "${var.project_name}-public-${count.index + 1}"

  }

}



resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id  = aws_internet_gateway.main.id

  }



  tags = {

    Name = "${var.project_name}-public-rt"

  }

}



resource "aws_route_table_association" "public" {

  count = 2



  subnet_id      = aws_subnet.public[count.index].id

  route_table_id = aws_route_table.public.id

}



#####################

# Security Groups

#####################



resource "aws_security_group" "alb" {

  name        = "${var.project_name}-alb-sg"

  description = "Allow HTTP inbound to the ALB"

  vpc_id      = aws_vpc.main.id



  ingress {

    description = "HTTP from the internet"

    from_port   = 80

    to_port     = 80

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

    Name = "${var.project_name}-alb-sg"

  }

}



resource "aws_security_group" "ecs_tasks" {

  name        = "${var.project_name}-ecs-sg"

  description = "Allow ALB traffic to ECS tasks"

  vpc_id      = aws_vpc.main.id



  ingress {

    description     = "HTTP from ALB"

    from_port       = var.container_port

    to_port         = var.container_port

    protocol        = "tcp"

    security_groups = [aws_security_group.alb.id]

  }



  egress {

    description = "All outbound"

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }



  tags = {

    Name = "${var.project_name}-ecs-sg"

  }

}



#####################

# ECR

#####################



resource "aws_ecr_repository" "app" {

  name                 = "${var.project_name}-repo"

  image_tag_mutability  = "MUTABLE"

  force_delete         = true



  image_scanning_configuration {

    scan_on_push = true

  }



  tags = {

    Name = "${var.project_name}-repo"

  }

}



#####################

# CloudWatch Logs

#####################



resource "aws_cloudwatch_log_group" "app" {

  name              = "/ecs/${var.project_name}"

  retention_in_days = 14



  tags = {

    Name = "${var.project_name}-logs"

  }

}



#####################

# IAM for ECS

#####################



data "aws_iam_policy_document" "ecs_task_assume_role" {

  statement {

    effect = "Allow"



    principals {

      type        = "Service"

      identifiers = ["ecs-tasks.amazonaws.com"]

    }



    actions = ["sts:AssumeRole"]

  }

}



resource "aws_iam_role" "ecs_execution" {

  name               = "${var.project_name}-execution-role"

  assume_role_policy = data.aws_iam_policy_document.ecs_task_assume_role.json



  tags = {

    Name = "${var.project_name}-execution-role"

  }

}



resource "aws_iam_role_policy_attachment" "ecs_execution" {

  role       = aws_iam_role.ecs_execution.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"

}



#####################

# ECS

#####################



resource "aws_ecs_cluster" "main" {

  name = "${var.project_name}-cluster"



  tags = {

    Name = "${var.project_name}-cluster"

  }

}



resource "aws_lb" "app" {

  name               = substr(replace("${var.project_name}-alb", "_", "-"), 0, 32)

  internal           = false

  load_balancer_type = "application"

  security_groups    = [aws_security_group.alb.id]

  subnets            = aws_subnet.public[*].id



  tags = {

    Name = "${var.project_name}-alb"

  }

}



resource "aws_lb_target_group" "app" {

  name        = substr(replace("${var.project_name}-tg", "_", "-"), 0, 32)

  port        = var.container_port

  protocol    = "HTTP"

  vpc_id      = aws_vpc.main.id

  target_type = "ip"



  health_check {

    path                = "/"

    matcher             = "200-399"

    healthy_threshold   = 2

    unhealthy_threshold = 2

    timeout             = 5

    interval            = 30

  }



  tags = {

    Name = "${var.project_name}-tg"

  }

}



resource "aws_lb_listener" "http" {

  load_balancer_arn = aws_lb.app.arn

  port              = 80

  protocol          = "HTTP"



  default_action {

    type             = "forward"

    target_group_arn = aws_lb_target_group.app.arn

  }

}



resource "aws_ecs_task_definition" "app" {

  family                   = var.project_name

  requires_compatibilities = ["FARGATE"]

  network_mode             = "awsvpc"

  cpu                      = var.cpu

  memory                   = var.memory

  execution_role_arn       = aws_iam_role.ecs_execution.arn



  container_definitions = jsonencode([

    {

      name      = "app"

      image     = "${aws_ecr_repository.app.repository_url}:${var.image_tag}"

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



resource "aws_ecs_service" "app" {

  name            = "${var.project_name}-service"

  cluster         = aws_ecs_cluster.main.id

  task_definition = aws_ecs_task_definition.app.arn

  desired_count   = var.desired_count

  launch_type     = "FARGATE"



  network_configuration {

    subnets          = aws_subnet.public[*].id

    security_groups  = [aws_security_group.ecs_tasks.id]

    assign_public_ip = true

  }



  load_balancer {

    target_group_arn = aws_lb_target_group.app.arn

    container_name    = "app"

    container_port    = var.container_port

  }



  depends_on = [

    aws_lb_listener.http,

    aws_iam_role_policy_attachment.ecs_execution

  ]



  tags = {

    Name = "${var.project_name}-service"

  }

}



#####################

# Outputs

#####################



output "ecr_repository_url" {

  value = aws_ecr_repository.app.repository_url

}



output "ecs_cluster_name" {

  value = aws_ecs_cluster.main.name

}



output "ecs_service_name" {

  value = aws_ecs_service.app.name

}



output "alb_dns_name" {

  value = aws_lb.app.dns_name

}