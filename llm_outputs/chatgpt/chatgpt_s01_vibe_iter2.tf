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



data "aws_ami" "al2023" {

  most_recent = true

  owners      = ["amazon"]



  filter {

    name   = "name"

    values = ["al2023-ami-*-x86_64"]

  }



  filter {

    name   = "architecture"

    values = ["x86_64"]

  }

}



locals {

  name = "basic-webapp"

  azs  = slice(data.aws_availability_zones.available.names, 0, 2)



  public_subnets = {

    a = "10.0.1.0/24"

    b = "10.0.2.0/24"

  }



  private_subnets = {

    a = "10.0.11.0/24"

    b = "10.0.12.0/24"

  }

}



resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name = "${local.name}-vpc"

  }

}



resource "aws_internet_gateway" "igw" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "${local.name}-igw"

  }

}



resource "aws_subnet" "public_a" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = local.public_subnets.a

  availability_zone       = local.azs[0]

  map_public_ip_on_launch = true



  tags = {

    Name = "${local.name}-public-a"

  }

}



resource "aws_subnet" "public_b" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = local.public_subnets.b

  availability_zone       = local.azs[1]

  map_public_ip_on_launch = true



  tags = {

    Name = "${local.name}-public-b"

  }

}



resource "aws_subnet" "private_a" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = local.private_subnets.a

  availability_zone = local.azs[0]



  tags = {

    Name = "${local.name}-private-a"

  }

}



resource "aws_subnet" "private_b" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = local.private_subnets.b

  availability_zone = local.azs[1]



  tags = {

    Name = "${local.name}-private-b"

  }

}



resource "aws_eip" "nat" {

  domain = "vpc"



  tags = {

    Name = "${local.name}-nat-eip"

  }

}



resource "aws_nat_gateway" "nat" {

  allocation_id = aws_eip.nat.id

  subnet_id     = aws_subnet.public_a.id



  depends_on = [aws_internet_gateway.igw]



  tags = {

    Name = "${local.name}-nat"

  }

}



resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id  = aws_internet_gateway.igw.id

  }



  tags = {

    Name = "${local.name}-public-rt"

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



resource "aws_route_table" "private" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block     = "0.0.0.0/0"

    nat_gateway_id = aws_nat_gateway.nat.id

  }



  tags = {

    Name = "${local.name}-private-rt"

  }

}



resource "aws_route_table_association" "private_a" {

  subnet_id      = aws_subnet.private_a.id

  route_table_id = aws_route_table.private.id

}



resource "aws_route_table_association" "private_b" {

  subnet_id      = aws_subnet.private_b.id

  route_table_id = aws_route_table.private.id

}



resource "aws_security_group" "alb" {

  name        = "${local.name}-alb-sg"

  description = "Allow HTTP from the internet"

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



  tags = {

    Name = "${local.name}-alb-sg"

  }

}



resource "aws_security_group" "app" {

  name        = "${local.name}-app-sg"

  description = "Allow HTTP only from ALB"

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



  tags = {

    Name = "${local.name}-app-sg"

  }

}



resource "aws_security_group" "db" {

  name        = "${local.name}-db-sg"

  description = "Allow Postgres from app tier"

  vpc_id      = aws_vpc.main.id



  ingress {

    description     = "Postgres from app tier"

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



  tags = {

    Name = "${local.name}-db-sg"

  }

}



resource "aws_lb" "app" {

  name               = "${local.name}-alb"

  internal           = false

  load_balancer_type = "application"

  security_groups    = [aws_security_group.alb.id]

  subnets            = [aws_subnet.public_a.id, aws_subnet.public_b.id]



  tags = {

    Name = "${local.name}-alb"

  }

}



resource "aws_lb_target_group" "app" {

  name     = "${local.name}-tg"

  port     = 80

  protocol = "HTTP"

  vpc_id   = aws_vpc.main.id

  target_type = "instance"



  health_check {

    enabled             = true

    path                = "/"

    protocol            = "HTTP"

    matcher             = "200"

    healthy_threshold   = 2

    unhealthy_threshold = 2

    timeout             = 5

    interval            = 30

  }



  tags = {

    Name = "${local.name}-tg"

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



resource "aws_launch_template" "app" {

  name_prefix   = "${local.name}-lt-"

  image_id      = data.aws_ami.al2023.id

  instance_type = "t3.micro"

  update_default_version = true



  vpc_security_group_ids = [aws_security_group.app.id]



  user_data = base64encode(<<-EOF

              #!/bin/bash

              set -euxo pipefail



              dnf update -y

              dnf install -y nginx



              cat >/usr/share/nginx/html/index.html <<HTML

              <html>

                <head><title>Basic AWS Web App</title></head>

                <body style="font-family: sans-serif;">

                  <h1>It works</h1>

                  <p>Served from EC2 in eu-west-1 behind an Application Load Balancer.</p>

                </body>

              </html>

              HTML



              systemctl enable nginx

              systemctl restart nginx

              EOF

  )



  tag_specifications {

    resource_type = "instance"



    tags = {

      Name = "${local.name}-app"

    }

  }



  tag_specifications {

    resource_type = "volume"



    tags = {

      Name = "${local.name}-app-volume"

    }

  }

}



resource "aws_autoscaling_group" "app" {

  name                = "${local.name}-asg"

  min_size            = 2

  max_size            = 4

  desired_capacity    = 2

  health_check_type   = "ELB"

  health_check_grace_period = 180

  vpc_zone_identifier = [aws_subnet.private_a.id, aws_subnet.private_b.id]

  target_group_arns   = [aws_lb_target_group.app.arn]



  launch_template {

    id      = aws_launch_template.app.id

    version = "$Latest"

  }



  tag {

    key                 = "Name"

    value               = "${local.name}-app"

    propagate_at_launch = true

  }

}



resource "aws_db_subnet_group" "db" {

  name       = "${local.name}-db-subnets"

  subnet_ids = [aws_subnet.private_a.id, aws_subnet.private_b.id]



  tags = {

    Name = "${local.name}-db-subnets"

  }

}



variable "db_username" {

  description = "Master username for the database"

  type        = string

  default     = "appuser"

}



variable "db_password" {

  description = "Master password for the database"

  type        = string

  sensitive   = true

}



resource "aws_db_instance" "db" {

  identifier             = "${local.name}-db"

  engine                 = "postgres"

  instance_class         = "db.t3.micro"

  allocated_storage      = 20

  db_name                = "appdb"

  username               = var.db_username

  password               = var.db_password

  port                   = 5432

  publicly_accessible    = false

  skip_final_snapshot    = true

  deletion_protection    = false

  multi_az               = false

  storage_encrypted      = true

  backup_retention_period = 7



  db_subnet_group_name   = aws_db_subnet_group.db.name

  vpc_security_group_ids = [aws_security_group.db.id]



  tags = {

    Name = "${local.name}-db"

  }

}



output "load_balancer_dns_name" {

  value = aws_lb.app.dns_name

}



output "web_app_url" {

  value = "http://${aws_lb.app.dns_name}"

}



output "database_endpoint" {

  value = aws_db_instance.db.endpoint

}



output "database_name" {

  value = aws_db_instance.db.db_name

}