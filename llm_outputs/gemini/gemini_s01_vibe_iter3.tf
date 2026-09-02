# ------------------------------------------------------------------------------

# 1. PROVIDER & REGION SPECIFICATION

# ------------------------------------------------------------------------------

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

  region = "eu-west-1" # Ireland

}



# ------------------------------------------------------------------------------

# 2. NETWORKING INFRASTRUCTURE (VPC, Subnets, Routing)

# ------------------------------------------------------------------------------

resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name = "webapp-vpc"

  }

}



resource "aws_internet_gateway" "igw" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "webapp-igw"

  }

}



# Public Subnets for ALB and EC2 Instances

resource "aws_subnet" "public_1" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.1.0/24"

  availability_zone       = "eu-west-1a"

  map_public_ip_on_launch = true



  tags = {

    Name = "webapp-public-eu-west-1a"

  }

}



resource "aws_subnet" "public_2" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.2.0/24"

  availability_zone       = "eu-west-1b"

  map_public_ip_on_launch = true



  tags = {

    Name = "webapp-public-eu-west-1b"

  }

}



# Private Subnets for Database (Isolated)

resource "aws_subnet" "private_1" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.3.0/24"

  availability_zone = "eu-west-1a"



  tags = {

    Name = "webapp-private-eu-west-1a"

  }

}



resource "aws_subnet" "private_2" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.4.0/24"

  availability_zone = "eu-west-1b"



  tags = {

    Name = "webapp-private-eu-west-1b"

  }

}



# Route Table for Public Subnets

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



resource "aws_route_table_association" "public_1" {

  subnet_id      = aws_subnet.public_1.id

  route_table_id = aws_route_table.public.id

}



resource "aws_route_table_association" "public_2" {

  subnet_id      = aws_subnet.public_2.id

  route_table_id = aws_route_table.public.id

}



# ------------------------------------------------------------------------------

# 3. FIREWALL & SECURITY GROUPS

# ------------------------------------------------------------------------------



# ALB Security Group: Accepts public HTTP traffic

resource "aws_security_group" "alb" {

  name        = "webapp-alb-sg"

  description = "Allow inbound public HTTP traffic"

  vpc_id      = aws_vpc.main.id



  ingress {

    description = "HTTP from Internet"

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



# EC2 Security Group: Accepts traffic ONLY from the ALB

resource "aws_security_group" "ec2" {

  name        = "webapp-ec2-sg"

  description = "Allow HTTP traffic from ALB"

  vpc_id      = aws_vpc.main.id



  ingress {

    description     = "HTTP from ALB"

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



# DB Security Group: Accepts traffic ONLY from the EC2 tier

resource "aws_security_group" "db" {

  name        = "webapp-db-sg"

  description = "Allow PostgreSQL traffic from EC2 instances"

  vpc_id      = aws_vpc.main.id



  ingress {

    description     = "PostgreSQL from EC2"

    from_port       = 5432

    to_port         = 5432

    protocol        = "tcp"

    security_groups = [aws_security_group.ec2.id]

  }



  egress {

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }



  tags = {

    Name = "webapp-db-sg"

  }

}



# ------------------------------------------------------------------------------

# 4. APPLICATION LOAD BALANCER

# ------------------------------------------------------------------------------

resource "aws_lb" "web" {

  name               = "webapp-alb"

  internal           = false

  load_balancer_type = "application"

  security_groups    = [aws_security_group.alb.id]

  subnets            = [aws_subnet.public_1.id, aws_subnet.public_2.id]



  tags = {

    Name = "webapp-alb"

  }

}



resource "aws_lb_target_group" "web" {

  name     = "webapp-tg"

  port     = 80

  protocol = "HTTP"

  vpc_id   = aws_vpc.main.id



  health_check {

    path                = "/"

    healthy_threshold   = 3

    unhealthy_threshold = 3

    timeout             = 5

    interval            = 30

    matcher             = "200"

  }

}



resource "aws_lb_listener" "http" {

  load_balancer_arn = aws_lb.web.arn

  port              = "80"

  protocol          = "HTTP"



  default_action {

    type             = "forward"

    target_group_arn = aws_lb_target_group.web.arn

  }

}



# ------------------------------------------------------------------------------

# 5. COMPUTE TIER (Launch Template & Auto Scaling Group)

# ------------------------------------------------------------------------------



# Fetch the latest Amazon Linux 2023 AMI

data "aws_ami" "amazon_linux" {

  most_recent = true

  owners      = ["amazon"]



  filter {

    name   = "name"

    values = ["al2023-ami-*-x86_64"]

  }

}



resource "aws_launch_template" "web" {

  name_prefix   = "webapp-template-"

  image_id      = data.aws_ami.amazon_linux.id

  instance_type = "t3.micro"



  network_interfaces {

    associate_public_ip_address = true

    security_groups             = [aws_security_group.ec2.id]

  }



  # Simple User Data to boot a basic Apache web server index page

  user_data = base64encode(<<-EOF

              #!/bin/bash

              dnf update -y

              dnf install -y httpd

              systemctl start httpd

              systemctl enable httpd

              echo "<h1>Hello from the AWS Web Application Tier running in Ireland!</h1>" > /var/www/html/index.html

              EOF

  )



  lifecycle {

    create_before_destroy = true

  }

}



resource "aws_autoscaling_group" "web" {

  name                = "webapp-asg"

  vpc_zone_identifier = [aws_subnet.public_1.id, aws_subnet.public_2.id]

  target_group_arns   = [aws_lb_target_group.web.arn]

  health_check_type   = "ELB"



  min_size         = 2

  max_size         = 4

  desired_capacity = 2



  launch_template {

    id      = aws_launch_template.web.id

    version = "$Latest"

  }



  tag {

    key                 = "Name"

    value               = "webapp-ec2"

    propagate_at_launch = true

  }

}



# ------------------------------------------------------------------------------

# 6. DATABASE TIER (Amazon RDS PostgreSQL)

# ------------------------------------------------------------------------------

resource "aws_db_subnet_group" "db_subnets" {

  name        = "webapp-db-subnet-group"

  description = "Database subnet group for multi-AZ placement"

  subnet_ids  = [aws_subnet.private_1.id, aws_subnet.private_2.id]



  tags = {

    Name = "webapp-db-subnet-group"

  }

}



resource "aws_db_instance" "postgres" {

  identifier             = "webapp-database"

  allocated_storage      = 20

  max_allocated_storage  = 100

  engine                 = "postgres"

  engine_version         = "15"

  instance_class         = "db.t4g.micro"

  db_name                = "app_db"

  username               = "db_admin"

  password               = "SuperSecretPassword123!" # In production, use secret managers or variables

  db_subnet_group_name   = aws_db_subnet_group.db_subnets.name

  vpc_security_group_ids = [aws_security_group.db.id]

  skip_final_snapshot    = true



  tags = {

    Name = "webapp-rds"

  }

}



# ------------------------------------------------------------------------------

# 7. OUTPUTS

# ------------------------------------------------------------------------------

output "alb_dns_name" {

  description = "The public URL used to access the application via the browser."

  value       = aws_lb.web.dns_name

}



output "rds_endpoint" {

  description = "The private connection string endpoint for the database."

  value       = aws_db_instance.postgres.endpoint

}