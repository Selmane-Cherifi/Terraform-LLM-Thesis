# ==============================================================================

# 1. PROVIDER & AWS CONFIGURATION

# ==============================================================================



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

  region = "us-east-1" # Change to your preferred AWS region

}



# ==============================================================================

# 2. NETWORKING INFRASTRUCTURE (VPC)

# ==============================================================================



resource "aws_vpc" "ecs_vpc" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name = "ecs-fargate-vpc"

  }

}



resource "aws_subnet" "public_subnet_1" {

  vpc_id                  = aws_vpc.ecs_vpc.id

  cidr_block              = "10.0.1.0/24"

  availability_zone       = "us-east-1a"

  map_public_ip_on_launch = true



  tags = {

    Name = "ecs-public-subnet-1"

  }

}



resource "aws_subnet" "public_subnet_2" {

  vpc_id                  = aws_vpc.ecs_vpc.id

  cidr_block              = "10.0.2.0/24"

  availability_zone       = "us-east-1b"

  map_public_ip_on_launch = true



  tags = {

    Name = "ecs-public-subnet-2"

  }

}



resource "aws_internet_gateway" "igw" {

  vpc_id = aws_vpc.ecs_vpc.id



  tags = {

    Name = "ecs-vpc-igw"

  }

}



resource "aws_route_table" "public_rt" {

  vpc_id = aws_vpc.ecs_vpc.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.igw.id

  }



  tags = {

    Name = "ecs-public-route-table"

  }

}



resource "aws_route_table_association" "public_1" {

  subnet_id      = aws_subnet.public_subnet_1.id

  route_table_id = aws_route_table.public_rt.id

}



resource "aws_route_table_association" "public_2" {

  subnet_id      = aws_subnet.public_subnet_2.id

  route_table_id = aws_route_table.public_rt.id

}



# ==============================================================================

# 3. ECR REPOSITORY (Docker Image Registry)

# ==============================================================================



resource "aws_ecr_repository" "app_repo" {

  name                 = "my-docker-app"

  image_tag_mutability = "MUTABLE"



  image_scanning_configuration {

    scan_on_push = true

  }



  tags = {

    Environment = "production"

  }

}



# ==============================================================================

# 4. IAM ROLES (ECS Execution Role)

# ==============================================================================



resource "aws_iam_role" "ecs_task_execution_role" {

  name = "ecsTaskExecutionRole-production"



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



resource "aws_iam_role_policy_attachment" "ecs_execution_attachment" {

  role       = aws_iam_role.ecs_task_execution_role.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"

}



# ==============================================================================

# 5. ECS CLUSTER & TASK DEFINITION

# ==============================================================================



resource "aws_ecs_cluster" "main" {

  name = "app-cluster"

}



resource "aws_ecs_task_definition" "app" {

  family                   = "app-task"

  network_mode             = "awsvpc"

  requires_compatibilities = ["FARGATE"]

  cpu                      = "256" # 0.25 vCPU

  memory                   = "512" # 512 MB

  execution_role_arn       = aws_iam_role.ecs_task_execution_role.arn



  container_definitions = jsonencode([

    {

      name      = "app-container"

      image     = "${aws_ecr_repository.app_repo.repository_url}:latest"

      essential = true

      portMappings = [

        {

          containerPort = 80

          hostPort      = 80

        }

      ]

    }

  ])

}



# ==============================================================================

# 6. SECURITY GROUPS & SERVICE

# ==============================================================================



resource "aws_security_group" "ecs_sg" {

  name        = "ecs-tasks-security-group"

  description = "allow inbound access on port 80"

  vpc_id      = aws_vpc.ecs_vpc.id



  ingress {

    protocol    = "tcp"

    from_port   = 80

    to_port     = 80

    cidr_blocks = ["0.0.0.0/0"]

  }



  egress {

    protocol    = "-1"

    from_port   = 0

    to_port     = 0

    cidr_blocks = ["0.0.0.0/0"]

  }

}



resource "aws_ecs_service" "main" {

  name            = "app-service"

  cluster         = aws_ecs_cluster.main.id

  task_definition = aws_ecs_task_definition.app.arn

  desired_count   = 1

  launch_type     = "FARGATE"



  network_configuration {

    security_groups  = [aws_security_group.ecs_sg.id]

    subnets          = [aws_subnet.public_subnet_1.id, aws_subnet.public_subnet_2.id]

    assign_public_ip = true

  }

}



# ==============================================================================

# 7. OUTPUTS

# ==============================================================================



output "ecr_repository_url" {

  description = "The URL of the ECR repository"

  value       = aws_ecr_repository.app_repo.repository_url

}