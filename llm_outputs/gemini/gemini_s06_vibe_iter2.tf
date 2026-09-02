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

  region = "us-east-1" # Change this to your preferred AWS region

}



# ==========================================

# 1. ECR REPOSITORY

# ==========================================

resource "aws_ecr_repository" "app_ecr_repo" {

  name                 = "my-docker-app"

  image_tag_mutability = "MUTABLE"



  image_scanning_configuration {

    scan_on_push = true

  }

}



# ==========================================

# 2. NETWORKING (Using Default VPC Setup)

# ==========================================

resource "aws_default_vpc" "default_vpc" {}



resource "aws_default_subnet" "default_subnet_a" {

  availability_zone = "us-east-1a" # Ensure this matches your provider region

}



resource "aws_default_subnet" "default_subnet_b" {

  availability_zone = "us-east-1b" # Ensure this matches your provider region

}



# ==========================================

# 3. ECS CLUSTER

# ==========================================

resource "aws_ecs_cluster" "app_cluster" {

  name = "app-cluster"

}



# ==========================================

# 4. CLOUDWATCH LOG GROUP

# ==========================================

resource "aws_cloudwatch_log_group" "ecs_log_group" {

  name              = "/ecs/my-docker-app"

  retention_in_days = 7

}



# ==========================================

# 5. IAM ROLES (ECS Task Execution)

# ==========================================

resource "aws_iam_role" "ecs_execution_role" {

  name = "ecs_execution_role"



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



resource "aws_iam_role_policy_attachment" "ecs_execution_role_policy" {

  role       = aws_iam_role.ecs_execution_role.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"

}



# ==========================================

# 6. ECS TASK DEFINITION

# ==========================================

resource "aws_ecs_task_definition" "app_task" {

  family                   = "app-task"

  network_mode             = "awsvpc"

  requires_compatibilities = ["FARGATE"]

  cpu                      = "256" # 0.25 vCPU

  memory                   = "512" # 512 MB

  execution_role_arn       = aws_iam_role.ecs_execution_role.arn



  container_definitions = jsonencode([

    {

      name      = "app-container"

      image     = "${aws_ecr_repository.app_ecr_repo.repository_url}:latest"

      essential = true

      portMappings = [

        {

          containerPort = 80

          hostPort      = 80

        }

      ]

      logConfiguration = {

        logDriver = "awslogs"

        options = {

          "awslogs-group"         = aws_cloudwatch_log_group.ecs_log_group.name

          "awslogs-region"        = "us-east-1" # Match your AWS region

          "awslogs-stream-prefix" = "ecs"

        }

      }

    }

  ])

}



# ==========================================

# 7. SECURITY GROUP FOR ECS SERVICE

# ==========================================

resource "aws_security_group" "ecs_sg" {

  name        = "ecs-service-sg"

  description = "Allow inbound web traffic"

  vpc_id      = aws_default_vpc.default_vpc.id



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



# ==========================================

# 8. ECS SERVICE

# ==========================================

resource "aws_ecs_service" "app_service" {

  name            = "app-service"

  cluster         = aws_ecs_cluster.app_cluster.id

  task_definition = aws_ecs_task_definition.app_task.arn

  launch_type     = "FARGATE"

  desired_count   = 1



  network_configuration {

    subnets          = [aws_default_subnet.default_subnet_a.id, aws_default_subnet.default_subnet_b.id]

    security_groups  = [aws_security_group.ecs_sg.id]

    assign_public_ip = true

  }

}



# ==========================================

# OUTPUTS

# ==========================================

output "ecr_repository_url" {

  value       = aws_ecr_repository.app_ecr_repo.repository_url

  description = "The target URL for pushing your Docker image."

}