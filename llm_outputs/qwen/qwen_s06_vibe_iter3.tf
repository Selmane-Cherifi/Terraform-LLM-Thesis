# ==========================================

# 1. Provider Configuration

# ==========================================

provider "aws" {

  region = var.aws_region

}



# ==========================================

# 2. Variables

# ==========================================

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



variable "container_port" {

  description = "Port exposed by the Docker container"

  type        = number

  default     = 80

}



variable "docker_image" {

  description = "Name of the docker image (without registry URL)"

  type        = string

  default     = "my-app"

}



# ==========================================

# 3. ECR Repository

# ==========================================

resource "aws_ecr_repository" "app_repo" {

  name                 = var.app_name

  image_tag_mutability = "MUTABLE"



  image_scanning_configuration {

    scan_on_push = true

  }

}



# ==========================================

# 4. IAM Roles for ECS

# ==========================================

# Role for ECS to pull images from ECR and send logs to CloudWatch

resource "aws_iam_role" "ecs_task_execution_role" {

  name = "${var.app_name}-ecs-execution-role"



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



# ==========================================

# 5. Networking (VPC, Subnets, IGW, Route Table)

# ==========================================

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



resource "aws_subnet" "public_1" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.1.0/24"

  availability_zone       = "${var.aws_region}a"

  map_public_ip_on_launch = true



  tags = {

    Name = "${var.app_name}-public-subnet-1"

  }

}



resource "aws_subnet" "public_2" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.2.0/24"

  availability_zone       = "${var.aws_region}b"

  map_public_ip_on_launch = true



  tags = {

    Name = "${var.app_name}-public-subnet-2"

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



# ==========================================

# 6. Security Group

# ==========================================

resource "aws_security_group" "ecs_sg" {

  name        = "${var.app_name}-ecs-sg"

  description = "Security group for ECS tasks"

  vpc_id      = aws_vpc.main.id



  ingress {

    description = "Allow inbound traffic on container port"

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



# ==========================================

# 7. ECS Cluster

# ==========================================

resource "aws_ecs_cluster" "main" {

  name = "${var.app_name}-cluster"



  setting {

    name  = "containerInsights"

    value = "enabled"

  }

}



# ==========================================

# 8. ECS Task Definition

# ==========================================

resource "aws_ecs_task_definition" "app" {

  family                   = "${var.app_name}-task"

  network_mode             = "awsvpc"

  requires_compatibilities = ["FARGATE"]

  cpu                      = "256"

  memory                   = "512"

  execution_role_arn       = aws_iam_role.ecs_task_execution_role.arn



  container_definitions = jsonencode([

    {

      name      = var.app_name

      image     = "${aws_ecr_repository.app_repo.repository_url}:latest"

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

          "awslogs-group"         = "/ecs/${var.app_name}"

          "awslogs-region"        = var.aws_region

          "awslogs-stream-prefix" = "ecs"

        }

      }

    }

  ])

}



# ==========================================

# 9. ECS Service

# ==========================================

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



  # Ensures the service waits for the task definition to be fully created

  depends_on = [

    aws_ecr_repository.app_repo,

    aws_iam_role_policy_attachment.ecs_task_execution_role_policy

  ]

}



# ==========================================

# 10. Outputs

# ==========================================

output "ecr_repository_url" {

  description = "The URL of the ECR repository"

  value       = aws_ecr_repository.app_repo.repository_url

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

  description = "The public IP of the running ECS task (may take a minute to populate after apply)"

  value       = length(aws_ecs_service.app.network_configuration[0].subnets) > 0 ? "Check AWS Console for Task ENI Public IP" : null

}