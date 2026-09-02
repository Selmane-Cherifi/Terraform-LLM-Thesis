# ------------------------------------------------------------------------------

# BASIC AWS WEB APPLICATION WITH LOAD BALANCER, EC2 AUTO SCALING, AND RDS

# Region: eu-west-1 (Ireland)

# Resources: VPC, public/private subnets, NAT Gateway, ALB, Auto Scaling Group,

#            Launch Template, Security Groups, RDS MySQL instance.

# Users access the application via the ALB DNS name.

# ------------------------------------------------------------------------------



terraform {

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

# VARIABLES

# ------------------------------------------------------------------------------

variable "aws_region" {

  description = "AWS region"

  type        = string

  default     = "eu-west-1"

}



variable "vpc_cidr" {

  description = "CIDR block for the VPC"

  type        = string

  default     = "10.0.0.0/16"

}



variable "public_subnet_cidrs" {

  description = "CIDR blocks for public subnets (one per AZ)"

  type        = list(string)

  default     = ["10.0.1.0/24", "10.0.2.0/24"]

}



variable "private_subnet_cidrs" {

  description = "CIDR blocks for private subnets (one per AZ)"

  type        = list(string)

  default     = ["10.0.10.0/24", "10.0.11.0/24"]

}



variable "availability_zones" {

  description = "Availability zones (must match number of subnets)"

  type        = list(string)

  default     = ["eu-west-1a", "eu-west-1b"]

}



variable "db_username" {

  description = "Master username for RDS database"

  type        = string

  default     = "admin"

}



variable "db_password" {

  description = "Master password for RDS database (sensitive)"

  type        = string

  sensitive   = true

}



# ------------------------------------------------------------------------------

# DATA SOURCES

# ------------------------------------------------------------------------------

data "aws_ami" "amazon_linux_2" {

  most_recent = true

  owners      = ["amazon"]



  filter {

    name   = "name"

    values = ["amzn2-ami-hvm-*-x86_64-gp2"]

  }



  filter {

    name   = "virtualization-type"

    values = ["hvm"]

  }

}



# ------------------------------------------------------------------------------

# VPC & NETWORKING

# ------------------------------------------------------------------------------

resource "aws_vpc" "main" {

  cidr_block           = var.vpc_cidr

  enable_dns_support   = true

  enable_dns_hostnames = true



  tags = {

    Name = "webapp-vpc"

  }

}



# Internet Gateway

resource "aws_internet_gateway" "igw" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "webapp-igw"

  }

}



# Public Subnets

resource "aws_subnet" "public" {

  count                   = length(var.public_subnet_cidrs)

  vpc_id                  = aws_vpc.main.id

  cidr_block              = var.public_subnet_cidrs[count.index]

  availability_zone       = var.availability_zones[count.index]

  map_public_ip_on_launch = true



  tags = {

    Name = "webapp-public-${var.availability_zones[count.index]}"

  }

}



# Private Subnets

resource "aws_subnet" "private" {

  count             = length(var.private_subnet_cidrs)

  vpc_id            = aws_vpc.main.id

  cidr_block        = var.private_subnet_cidrs[count.index]

  availability_zone = var.availability_zones[count.index]



  tags = {

    Name = "webapp-private-${var.availability_zones[count.index]}"

  }

}



# Public Route Table & Association

resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.igw.id

  }



  tags = {

    Name = "webapp-public-rt"

  }

}



resource "aws_route_table_association" "public" {

  count          = length(aws_subnet.public)

  subnet_id      = aws_subnet.public[count.index].id

  route_table_id = aws_route_table.public.id

}



# Elastic IP for NAT Gateway

resource "aws_eip" "nat" {

  domain = "vpc"



  tags = {

    Name = "webapp-nat-eip"

  }

}



# NAT Gateway (in public subnet 0)

resource "aws_nat_gateway" "nat" {

  allocation_id = aws_eip.nat.id

  subnet_id     = aws_subnet.public[0].id



  tags = {

    Name = "webapp-nat"

  }



  depends_on = [aws_internet_gateway.igw]

}



# Private Route Table & Association (route internet through NAT)

resource "aws_route_table" "private" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block     = "0.0.0.0/0"

    nat_gateway_id = aws_nat_gateway.nat.id

  }



  tags = {

    Name = "webapp-private-rt"

  }

}



resource "aws_route_table_association" "private" {

  count          = length(aws_subnet.private)

  subnet_id      = aws_subnet.private[count.index].id

  route_table_id = aws_route_table.private.id

}



# ------------------------------------------------------------------------------

# SECURITY GROUPS

# ------------------------------------------------------------------------------

# ALB Security Group – allows HTTP from anywhere

resource "aws_security_group" "alb" {

  name        = "webapp-alb-sg"

  description = "Allow HTTP traffic to ALB"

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

    Name = "webapp-alb-sg"

  }

}



# EC2 Security Group – allows HTTP only from ALB

resource "aws_security_group" "ec2" {

  name        = "webapp-ec2-sg"

  description = "Allow HTTP from ALB only"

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



  tags = {

    Name = "webapp-ec2-sg"

  }

}



# RDS Security Group – allows MySQL from EC2 instances

resource "aws_security_group" "db" {

  name        = "webapp-db-sg"

  description = "Allow MySQL from EC2 SG"

  vpc_id      = aws_vpc.main.id



  ingress {

    from_port       = 3306

    to_port         = 3306

    protocol        = "tcp"

    security_groups = [aws_security_group.ec2.id]

  }



  tags = {

    Name = "webapp-db-sg"

  }

}



# ------------------------------------------------------------------------------

# LAUNCH TEMPLATE & USER DATA

# ------------------------------------------------------------------------------

# User data script to install and start a simple web server

locals {

  user_data = <<-EOF

    #!/bin/bash

    yum update -y

    yum install -y httpd

    systemctl start httpd

    systemctl enable httpd

    INSTANCE_ID=$(curl -s http://169.254.169.254/latest/meta-data/instance-id)

    AZ=$(curl -s http://169.254.169.254/latest/meta-data/placement/availability-zone)

    cat <<HTML > /var/www/html/index.html

    <!DOCTYPE html>

    <html>

    <head><title>Web App</title></head>

    <body>

    <h1>Welcome to the Web Application</h1>

    <p>Instance ID: ${INSTANCE_ID}</p>

    <p>Availability Zone: ${AZ}</p>

    <p>Backend database endpoint: ${aws_db_instance.default.endpoint}</p>

    </body>

    </html>

    HTML

  EOF

}



resource "aws_launch_template" "webapp" {

  name_prefix   = "webapp-lt-"

  image_id      = data.aws_ami.amazon_linux_2.id

  instance_type = "t3.micro"



  user_data = base64encode(local.user_data)



  network_interfaces {

    associate_public_ip_address = false

    security_groups             = [aws_security_group.ec2.id]

  }



  tag_specifications {

    resource_type = "instance"

    tags = {

      Name = "webapp-instance"

    }

  }



  lifecycle {

    create_before_destroy = true

  }

}



# ------------------------------------------------------------------------------

# AUTO SCALING GROUP

# ------------------------------------------------------------------------------

resource "aws_autoscaling_group" "webapp" {

  name               = "webapp-asg"

  vpc_zone_identifier = aws_subnet.private[*].id

  min_size           = 2

  max_size           = 2

  desired_capacity   = 2

  health_check_type  = "ELB"



  launch_template {

    id      = aws_launch_template.webapp.id

    version = "$Latest"

  }



  target_group_arns = [aws_lb_target_group.webapp.arn]



  tag {

    key                 = "Name"

    value               = "webapp-instance"

    propagate_at_launch = true

  }

}



# ------------------------------------------------------------------------------

# LOAD BALANCER & TARGET GROUP

# ------------------------------------------------------------------------------

resource "aws_lb" "webapp" {

  name               = "webapp-alb"

  internal           = false

  load_balancer_type = "application"

  security_groups    = [aws_security_group.alb.id]

  subnets            = aws_subnet.public[*].id



  tags = {

    Name = "webapp-alb"

  }

}



resource "aws_lb_target_group" "webapp" {

  name     = "webapp-tg"

  port     = 80

  protocol = "HTTP"

  vpc_id   = aws_vpc.main.id



  health_check {

    enabled             = true

    path                = "/"

    port                = "traffic-port"

    healthy_threshold   = 2

    unhealthy_threshold = 2

    timeout             = 5

    interval            = 30

  }



  tags = {

    Name = "webapp-tg"

  }

}



resource "aws_lb_listener" "webapp" {

  load_balancer_arn = aws_lb.webapp.arn

  port              = 80

  protocol          = "HTTP"



  default_action {

    type             = "forward"

    target_group_arn = aws_lb_target_group.webapp.arn

  }

}



# ------------------------------------------------------------------------------

# RDS DATABASE (MySQL)

# ------------------------------------------------------------------------------

resource "aws_db_subnet_group" "default" {

  name       = "webapp-db-subnet-group"

  subnet_ids = aws_subnet.private[*].id



  tags = {

    Name = "webapp-db-subnet-group"

  }

}



resource "aws_db_instance" "default" {

  identifier             = "webapp-db"

  engine                 = "mysql"

  engine_version         = "8.0"

  instance_class         = "db.t3.micro"

  allocated_storage      = 20

  storage_type           = "gp3"

  storage_encrypted      = true

  username               = var.db_username

  password               = var.db_password

  db_subnet_group_name   = aws_db_subnet_group.default.name

  vpc_security_group_ids = [aws_security_group.db.id]

  publicly_accessible    = false

  skip_final_snapshot    = true

  backup_retention_period = 7



  tags = {

    Name = "webapp-db"

  }

}



# ------------------------------------------------------------------------------

# OUTPUTS

# ------------------------------------------------------------------------------

output "alb_dns_name" {

  description = "DNS name of the Application Load Balancer"

  value       = aws_lb.webapp.dns_name

}



output "rds_endpoint" {

  description = "Connection endpoint for the RDS database"

  value       = aws_db_instance.default.endpoint

}



output "rds_username" {

  description = "Master username for RDS (password is sensitive, not shown)"

  value       = var.db_username

}