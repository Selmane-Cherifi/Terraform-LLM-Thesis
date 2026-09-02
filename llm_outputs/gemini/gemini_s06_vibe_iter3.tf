terraform {

  required_version = ">= 1.0.0"

  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

  }

}



provider "aws" {

  region = "us-east-1" # Change to your preferred region

}



# ==========================================

# 1. NETWORKING (VPC, Subnets, Security Groups)

# ==========================================



# Fetch available Availability Zones

data "aws_availability_zones" "available" {

  state = "available"

}



resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = { Name = "ecs-vpc" }

}



resource "aws_subnet" "public_1" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.1.0/24"

  availability_zone       = data.aws_availability_zones.available.names[0]

  map_public_ip_on_launch = true



  tags = { Name = "ecs-public-1" }

}



resource "aws_subnet" "public_2" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.2.0/24"

  availability_zone       = data.aws_availability_zones.available.names[1]

  map_public_ip_on_launch = true



  tags = { Name = "ecs-public-2" }

}



resource "aws_internet_gateway" "gw" {

  vpc_id = aws_vpc.main.id

  tags   = { Name = "ecs-igw" }

}



resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.gw.id

  }



  tags = { Name = "ecs-public-rt" }

}



resource "aws_route_table_association" "public_1" {

  subnet_id      = aws_subnet.public_1.id

  route_table_id = aws_route_table.public.id

}



resource "aws_route_table_association" "public_2" {

  subnet_id      = aws_subnet.public_2.id

  route_table_id = aws_route_table.public.id

}



# Security Group for ALB (Allows internet traffic)

resource "aws_security_group" "alb" {

  name        = "ecs-alb-sg"

  description = "Allow HTTP inbound traffic"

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

}



# Security Group for ECS Tasks (Allows traffic ONLY from the ALB)

resource "aws_security_group" "ecs_tasks" {

  name        = "ecs-tasks-sg"

  description = "Allow inbound traffic from ALB only"

  vpc_id      = aws_vpc.main.id



  ingress {

    from_port       = 80

    to_port         = 80

    protocol        = "tcp"

    security_groups = [aws_security_group.alb.id]

  }



  egress {

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }

}



# ==========================================

# 2. LOAD BALANCER

# ==========================================



resource "aws_lb" "main" {

  name               = "ecs-alb"

  internal           = false

  load_balancer_type = "application"

  security_groups    = [aws_security_group.alb.id]

  subnets            = [aws_subnet.public_1.id, aws_subnet.public_2.id]

}



resource "aws_lb_target_group" "app" {

  name        = "ecs-target-group"

  port        = 80

  protocol    = "HTTP"

  vpc_id      = aws_vpc.main.id

  target_type = "ip" # Required for Fargate



  health_check {

    path                = "/"

    healthy_threshold   = 3

    unhealthy_threshold = 3

    timeout             = 5

    interval            = 30

    matcher             = "200"

  }

}



resource "aws_lb_listener" "front_end" {

  load_balancer_arn = aws_lb.main.arn

  port              = "80"

  protocol          = "HTTP"



  default_action {

    type             = "forward"

    target_group_arn = aws_lb_target_group.app.arn

  }

}



# ==========================================

# 3. IAM ROLES (ECS Execution & Task Roles)

# ==========================================



# Execution Role allows ECS to pull images from ECR and send logs to CloudWatch

resource "aws_iam_role" "ecs_execution_role" {

  name = "ecs-execution-role"



  assume_role_policy = jsonencode({

    Version = "2012-10-17"

    Statement = [{

      Action    = "sts:AssumeRole"

      Effect    = "Allow"

      Principal = { Service = "ecs-tasks.amazonaws.com" }

    }]

  })

}



resource "aws_iam_role_policy_attachment" "ecs_execution" {

  role       = aws_iam_role.ecs_execution_role.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"

}



# CloudWatch Logs Group for the Container

resource "aws_cloudwatch_log_group" "ecs" {

  name              = "/ecs/my-app"

  retention_in_days = 7

}



# ==========================================

# 4. ECR REPOSITORY

# ==========================================



resource "aws_ecr_repository" "app" {

  name                 = "my-docker-app"

  image_tag_mutability = "MUTABLE"



  image_scanning_configuration {

    scan_on_push = true

  }

}



# ==========================================

# 5. ECS CLUSTER & SERVICE

# ==========================================



resource "aws_ecs_cluster" "main" {

  name = "my-ecs-cluster"

}



resource "aws_ecs_task_definition" "app" {

  family                   = "my-app-task"

  network_mode             = "awsvpc" # Required for Fargate

  requires_compatibilities = ["FARGATE"]

  cpu                      = "256" # 0.25 vCPU

  memory                   = "512" # 512 MB

  execution_role_arn       = aws_iam_role.ecs_execution_role.arn



  container_definitions = jsonencode([{

    name      = "my-app"

    image     = "${aws_ecr_repository.app.repository_url}:latest"

    essential = true

    portMappings = [{

      containerPort = 80

      hostPort      = 80

    }]

    logConfiguration = {

      logDriver = "awslogs"

      options = {

        "awslogs-group"         = aws_cloudwatch_log_group.ecs.name

        "awslogs-region"        = "us-east-1"

        "awslogs-stream-prefix" = "ecs"

      }

    }

  }])

}



resource "aws_ecs_service" "main" {

  name            = "my-app-service"

  cluster         = aws_ecs_cluster.main.id

  task_definition = aws_ecs_task_definition.app.arn

  desired_count   = 1

  launch_type     = "FARGATE"



  network_configuration {

    subnets          = [aws_subnet.public_1.id, aws_subnet.public_2.id]

    security_groups  = [aws_security_group.ecs_tasks.id]

    assign_public_ip = true # Required if tasks are in a public subnet to pull images from ECR

  }



  load_balancer {

    target_group_arn = aws_lb_target_group.app.arn

    container_name   = "my-app"

    container_port   = 80

  }



  depends_on = [aws_lb_listener.front_end]

}



# ==========================================

# 6. OUTPUTS

# ==========================================



output "ecr_repository_url" {

  description = "The URL of the ECR repository"

  value       = aws_ecr_repository.app.repository_url

}



output "alb_dns_name" {

  description = "The DNS name of the load balancer to access your app"

  value       = aws_lb.main.dns_name

}