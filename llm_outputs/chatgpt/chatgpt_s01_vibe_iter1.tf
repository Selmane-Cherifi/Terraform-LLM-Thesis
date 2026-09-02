terraform {

  required_version = ">= 1.5.0"



  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 6.0"

    }

  }

}



provider "aws" {

  region = "eu-west-1"

}



data "aws_availability_zones" "available" {

  state = "available"

}



data "aws_ssm_parameter" "al2023_ami" {

  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"

}



data "aws_caller_identity" "current" {}



locals {

  name_prefix = "basic-webapp"

  azs         = slice(data.aws_availability_zones.available.names, 0, 2)



  tags = {

    Project   = local.name_prefix

    ManagedBy = "Terraform"

  }

}



variable "instance_type" {

  description = "EC2 instance type for the app tier"

  type        = string

  default     = "t3.micro"

}



variable "db_name" {

  description = "Database name"

  type        = string

  default     = "appdb"

}



variable "db_username" {

  description = "Database master username"

  type        = string

  default     = "appuser"

}



variable "db_password" {

  description = "Database master password"

  type        = string

  sensitive   = true

}



resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_support   = true

  enable_dns_hostnames = true



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-vpc"

  })

}



resource "aws_internet_gateway" "igw" {

  vpc_id = aws_vpc.main.id



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-igw"

  })

}



resource "aws_subnet" "public_a" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.1.0/24"

  availability_zone       = local.azs[0]

  map_public_ip_on_launch  = true



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-public-a"

    Tier = "public"

  })

}



resource "aws_subnet" "public_b" {

  vpc_id                 = aws_vpc.main.id

  cidr_block             = "10.0.2.0/24"

  availability_zone      = local.azs[1]

  map_public_ip_on_launch = true



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-public-b"

    Tier = "public"

  })

}



resource "aws_subnet" "private_a" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.11.0/24"

  availability_zone  = local.azs[0]



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-private-a"

    Tier = "private"

  })

}



resource "aws_subnet" "private_b" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.12.0/24"

  availability_zone  = local.azs[1]



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-private-b"

    Tier = "private"

  })

}



resource "aws_eip" "nat" {

  domain = "vpc"



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-nat-eip"

  })

}



resource "aws_nat_gateway" "nat" {

  allocation_id = aws_eip.nat.id

  subnet_id     = aws_subnet.public_a.id



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-nat"

  })



  depends_on = [aws_internet_gateway.igw]

}



resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id  = aws_internet_gateway.igw.id

  }



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-public-rt"

  })

}



resource "aws_route_table_association" "public_a" {

  subnet_id      = aws_subnet.public_a.id

  route_table_id  = aws_route_table.public.id

}



resource "aws_route_table_association" "public_b" {

  subnet_id      = aws_subnet.public_b.id

  route_table_id  = aws_route_table.public.id

}



resource "aws_route_table" "private" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block     = "0.0.0.0/0"

    nat_gateway_id  = aws_nat_gateway.nat.id

  }



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-private-rt"

  })

}



resource "aws_route_table_association" "private_a" {

  subnet_id      = aws_subnet.private_a.id

  route_table_id  = aws_route_table.private.id

}



resource "aws_route_table_association" "private_b" {

  subnet_id      = aws_subnet.private_b.id

  route_table_id  = aws_route_table.private.id

}



resource "aws_security_group" "alb" {

  name        = "${local.name_prefix}-alb-sg"

  description = "Allow internet traffic to the ALB"

  vpc_id      = aws_vpc.main.id



  ingress {

    description = "HTTP from internet"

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



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-alb-sg"

  })

}



resource "aws_security_group" "app" {

  name        = "${local.name_prefix}-app-sg"

  description = "Allow traffic from the ALB to the app instances"

  vpc_id      = aws_vpc.main.id



  ingress {

    description     = "HTTP from ALB"

    from_port       = 80

    to_port         = 80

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



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-app-sg"

  })

}



resource "aws_security_group" "db" {

  name        = "${local.name_prefix}-db-sg"

  description = "Allow PostgreSQL only from app instances"

  vpc_id      = aws_vpc.main.id



  ingress {

    description     = "PostgreSQL from app tier"

    from_port       = 5432

    to_port         = 5432

    protocol        = "tcp"

    security_groups = [aws_security_group.app.id]

  }



  egress {

    description = "All outbound"

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-db-sg"

  })

}



resource "aws_lb" "app" {

  name               = "${local.name_prefix}-alb"

  load_balancer_type  = "application"

  internal            = false

  security_groups     = [aws_security_group.alb.id]

  subnets             = [aws_subnet.public_a.id, aws_subnet.public_b.id]



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-alb"

  })

}



resource "aws_lb_target_group" "app" {

  name        = "${local.name_prefix}-tg"

  port        = 80

  protocol    = "HTTP"

  vpc_id      = aws_vpc.main.id

  target_type = "instance"



  health_check {

    enabled             = true

    path                = "/"

    protocol            = "HTTP"

    matcher             = "200-399"

    interval            = 30

    timeout             = 5

    healthy_threshold   = 2

    unhealthy_threshold  = 2

  }



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-tg"

  })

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



resource "aws_launch_template" "app" {

  name_prefix   = "${local.name_prefix}-lt-"

  image_id      = data.aws_ssm_parameter.al2023_ami.value

  instance_type = var.instance_type



  vpc_security_group_ids = [aws_security_group.app.id]



  user_data = base64encode(<<-EOF

              #!/bin/bash

              set -euxo pipefail



              dnf update -y

              dnf install -y nginx curl



              INSTANCE_ID="$(curl -s http://169.254.169.254/latest/meta-data/instance-id || true)"



              cat >/usr/share/nginx/html/index.html <<HTML

              <html>

                <head><title>Basic AWS Web App</title></head>

                <body>

                  <h1>It works</h1>

                  <p>Served from EC2 instance: ${INSTANCE_ID}</p>

                </body>

              </html>

              HTML



              systemctl enable nginx

              systemctl restart nginx

              EOF

  )



  metadata_options {

    http_tokens = "required"

  }



  tag_specifications {

    resource_type = "instance"



    tags = merge(local.tags, {

      Name = "${local.name_prefix}-app"

    })

  }



  tag_specifications {

    resource_type = "volume"



    tags = merge(local.tags, {

      Name = "${local.name_prefix}-app-volume"

    })

  }



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-lt"

  })

}



resource "aws_autoscaling_group" "app" {

  name                = "${local.name_prefix}-asg"

  min_size            = 2

  max_size            = 4

  desired_capacity    = 2

  vpc_zone_identifier = [aws_subnet.private_a.id, aws_subnet.private_b.id]

  health_check_type    = "ELB"

  health_check_grace_period = 180



  launch_template {

    id      = aws_launch_template.app.id

    version = "$Latest"

  }



  target_group_arns = [aws_lb_target_group.app.arn]



  tag {

    key                 = "Name"

    value               = "${local.name_prefix}-app"

    propagate_at_launch = true

  }



  tag {

    key                 = "Project"

    value               = local.name_prefix

    propagate_at_launch = true

  }

}



resource "aws_db_subnet_group" "db" {

  name       = "${local.name_prefix}-db-subnets"

  subnet_ids = [aws_subnet.private_a.id, aws_subnet.private_b.id]



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-db-subnets"

  })

}



resource "aws_db_instance" "db" {

  identifier             = "${local.name_prefix}-db"

  engine                 = "postgres"

  instance_class         = "db.t3.micro"

  allocated_storage      = 20

  storage_encrypted      = true



  db_name                = var.db_name

  username               = var.db_username

  password               = var.db_password



  publicly_accessible    = false

  multi_az               = false

  skip_final_snapshot    = true

  deletion_protection    = false

  backup_retention_period = 7



  vpc_security_group_ids = [aws_security_group.db.id]

  db_subnet_group_name   = aws_db_subnet_group.db.name



  tags = merge(local.tags, {

    Name = "${local.name_prefix}-db"

  })

}



output "alb_dns_name" {

  value = aws_lb.app.dns_name

}



output "alb_zone_id" {

  value = aws_lb.app.zone_id

}



output "db_endpoint" {

  value = aws_db_instance.db.endpoint

}



output "db_name" {

  value = var.db_name

}