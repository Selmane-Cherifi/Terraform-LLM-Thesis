terraform {

  required_version = ">= 1.0"

  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

    random = {

      source  = "hashicorp/random"

      version = "~> 3.0"

    }

  }

}



provider "aws" {

  region = "eu-west-1"

}



# Random password for the database

resource "random_password" "db_password" {

  length  = 16

  special = false

}



# Get latest Amazon Linux 2 AMI

data "aws_ami" "amazon_linux_2" {

  most_recent = true

  owners      = ["amazon"]



  filter {

    name   = "name"

    values = ["amzn2-ami-hvm-*-x86_64-gp2"]

  }



  filter {

    name   = "architecture"

    values = ["x86_64"]

  }

}



# Use two availability zones

data "aws_availability_zones" "available" {

  state = "available"

}



# ─────────────────────────── NETWORKING ───────────────────────────

resource "aws_vpc" "app_vpc" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = { Name = "app-vpc" }

}



# Public subnets (for ALB)

resource "aws_subnet" "public" {

  count                   = 2

  vpc_id                  = aws_vpc.app_vpc.id

  cidr_block              = cidrsubnet(aws_vpc.app_vpc.cidr_block, 8, count.index)

  availability_zone       = data.aws_availability_zones.available.names[count.index]

  map_public_ip_on_launch = true



  tags = { Name = "public-subnet-${count.index}" }

}



# Private subnets (for EC2 and RDS)

resource "aws_subnet" "private" {

  count             = 2

  vpc_id            = aws_vpc.app_vpc.id

  cidr_block        = cidrsubnet(aws_vpc.app_vpc.cidr_block, 8, count.index + 2)

  availability_zone = data.aws_availability_zones.available.names[count.index]



  tags = { Name = "private-subnet-${count.index}" }

}



# Internet Gateway

resource "aws_internet_gateway" "igw" {

  vpc_id = aws_vpc.app_vpc.id



  tags = { Name = "app-igw" }

}



# Elastic IP for NAT Gateway

resource "aws_eip" "nat" {

  domain = "vpc"

}



# NAT Gateway in first public subnet

resource "aws_nat_gateway" "nat" {

  allocation_id = aws_eip.nat.id

  subnet_id     = aws_subnet.public[0].id



  tags = { Name = "app-nat" }

}



# Route tables

resource "aws_route_table" "public" {

  vpc_id = aws_vpc.app_vpc.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.igw.id

  }



  tags = { Name = "public-rt" }

}



resource "aws_route_table_association" "public" {

  count          = 2

  subnet_id      = aws_subnet.public[count.index].id

  route_table_id = aws_route_table.public.id

}



resource "aws_route_table" "private" {

  vpc_id = aws_vpc.app_vpc.id



  route {

    cidr_block     = "0.0.0.0/0"

    nat_gateway_id = aws_nat_gateway.nat.id

  }



  tags = { Name = "private-rt" }

}



resource "aws_route_table_association" "private" {

  count          = 2

  subnet_id      = aws_subnet.private[count.index].id

  route_table_id = aws_route_table.private.id

}



# ─────────────────────── SECURITY GROUPS ───────────────────────

resource "aws_security_group" "alb_sg" {

  name        = "alb-sg"

  description = "Allow HTTP from internet"

  vpc_id      = aws_vpc.app_vpc.id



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



  tags = { Name = "alb-sg" }

}



resource "aws_security_group" "ec2_sg" {

  name        = "ec2-sg"

  description = "Allow HTTP only from ALB"

  vpc_id      = aws_vpc.app_vpc.id



  ingress {

    from_port       = 80

    to_port         = 80

    protocol        = "tcp"

    security_groups = [aws_security_group.alb_sg.id]

  }



  egress {

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }



  tags = { Name = "ec2-sg" }

}



resource "aws_security_group" "rds_sg" {

  name        = "rds-sg"

  description = "Allow MySQL from EC2 instances"

  vpc_id      = aws_vpc.app_vpc.id



  ingress {

    from_port       = 3306

    to_port         = 3306

    protocol        = "tcp"

    security_groups = [aws_security_group.ec2_sg.id]

  }



  egress {

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }



  tags = { Name = "rds-sg" }

}



# ─────────────────────────── DATABASE ────────────────────────────

resource "aws_db_subnet_group" "db_subnet" {

  name       = "app-db-subnet"

  subnet_ids = aws_subnet.private[*].id



  tags = { Name = "app-db-subnet" }

}



resource "aws_db_instance" "app_db" {

  identifier             = "app-db"

  engine                 = "mysql"

  engine_version         = "8.0"

  instance_class         = "db.t3.micro"

  allocated_storage      = 20

  db_name                = "appdb"

  username               = "admin"

  password               = random_password.db_password.result

  db_subnet_group_name   = aws_db_subnet_group.db_subnet.name

  vpc_security_group_ids = [aws_security_group.rds_sg.id]

  skip_final_snapshot    = true

  publicly_accessible    = false



  tags = { Name = "app-db" }

}



# ────────────────── LOAD BALANCER & TARGET GROUP ─────────────────

resource "aws_lb" "app" {

  name               = "app-alb"

  internal           = false

  load_balancer_type = "application"

  security_groups    = [aws_security_group.alb_sg.id]

  subnets            = aws_subnet.public[*].id



  enable_deletion_protection = false



  tags = { Name = "app-alb" }

}



resource "aws_lb_target_group" "app_tg" {

  name     = "app-tg"

  port     = 80

  protocol = "HTTP"

  vpc_id   = aws_vpc.app_vpc.id



  health_check {

    path                = "/"

    interval            = 30

    timeout             = 5

    healthy_threshold   = 2

    unhealthy_threshold = 2

  }



  tags = { Name = "app-tg" }

}



resource "aws_lb_listener" "http" {

  load_balancer_arn = aws_lb.app.arn

  port              = 80

  protocol          = "HTTP"



  default_action {

    type             = "forward"

    target_group_arn = aws_lb_target_group.app_tg.arn

  }

}



# ──────────────────── EC2 INSTANCES (ASG) ───────────────────────

resource "aws_launch_template" "app" {

  name_prefix   = "app-lt-"

  image_id      = data.aws_ami.amazon_linux_2.id

  instance_type = "t3.micro"



  vpc_security_group_ids = [aws_security_group.ec2_sg.id]



  user_data = base64encode(<<-EOF

    #!/bin/bash

    yum update -y

    yum install -y httpd

    systemctl start httpd

    systemctl enable httpd

    echo "<h1>Hello from Terraform</h1><p>DB Endpoint: ${aws_db_instance.app_db.address}</p>" > /var/www/html/index.html

  EOF

  )



  tag_specifications {

    resource_type = "instance"

    tags = { Name = "app-server" }

  }

}



resource "aws_autoscaling_group" "app_asg" {

  desired_capacity    = 2

  max_size            = 3

  min_size            = 1

  vpc_zone_identifier = aws_subnet.private[*].id

  target_group_arns   = [aws_lb_target_group.app_tg.arn]



  health_check_type         = "ELB"

  health_check_grace_period = 300



  launch_template {

    id      = aws_launch_template.app.id

    version = "$Latest"

  }



  tag {

    key                 = "Name"

    value               = "app-server"

    propagate_at_launch = true

  }

}



# ──────────────────────────── OUTPUTS ────────────────────────────

output "alb_dns_name" {

  description = "Public DNS name of the load balancer – use this to access the app"

  value       = aws_lb.app.dns_name

}



output "db_endpoint" {

  description = "RDS instance endpoint"

  value       = aws_db_instance.app_db.address

}



output "db_password" {

  description = "Database admin password (sensitive)"

  value       = random_password.db_password.result

  sensitive   = true

}