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

  region = "eu-west-1"

}



# ------------------------------------------------------------------------------

# Data Sources

# ------------------------------------------------------------------------------



# Fetch the latest Amazon Linux 2023 AMI

data "aws_ami" "amazon_linux" {

  most_recent = true

  owners      = ["amazon"]



  filter {

    name   = "name"

    values = ["al2023-ami-2023.*-x86_64"]

  }



  filter {

    name   = "virtualization-type"

    values = ["hvm"]

  }

}



# ------------------------------------------------------------------------------

# Networking (VPC, Subnets, IGW, Route Tables)

# ------------------------------------------------------------------------------



resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name = "webapp-vpc"

  }

}



resource "aws_internet_gateway" "main" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "webapp-igw"

  }

}



# Create 2 public subnets in different availability zones for high availability

resource "aws_subnet" "public" {

  count                   = 2

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.${count.index + 1}.0/24"

  availability_zone       = element(["eu-west-1a", "eu-west-1b"], count.index)

  map_public_ip_on_launch = true



  tags = {

    Name = "webapp-public-subnet-${count.index + 1}"

  }

}



resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.main.id

  }



  tags = {

    Name = "webapp-public-rt"

  }

}



resource "aws_route_table_association" "public" {

  count          = 2

  subnet_id      = aws_subnet.public[count.index].id

  route_table_id = aws_route_table.public.id

}



# ------------------------------------------------------------------------------

# Security Groups

# ------------------------------------------------------------------------------



# ALB Security Group: Allow HTTP from anywhere

resource "aws_security_group" "alb" {

  name        = "webapp-alb-sg"

  description = "Allow HTTP inbound traffic"

  vpc_id      = aws_vpc.main.id



  ingress {

    description = "HTTP from anywhere"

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



# EC2 Security Group: Allow HTTP only from the ALB

resource "aws_security_group" "ec2" {

  name        = "webapp-ec2-sg"

  description = "Allow HTTP inbound from ALB"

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



# Database Security Group: Allow MySQL only from EC2 instances

resource "aws_security_group" "db" {

  name        = "webapp-db-sg"

  description = "Allow MySQL inbound from EC2"

  vpc_id      = aws_vpc.main.id



  ingress {

    description     = "MySQL from EC2"

    from_port       = 3306

    to_port         = 3306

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

# Compute (EC2 Instances)

# ------------------------------------------------------------------------------



resource "aws_instance" "web" {

  count                  = 2

  ami                    = data.aws_ami.amazon_linux.id

  instance_type          = "t3.micro"

  subnet_id              = aws_subnet.public[count.index].id

  vpc_security_group_ids = [aws_security_group.ec2.id]



  # User data to install and start a simple Apache web server

  user_data = <<-EOF

              #!/bin/bash

              yum update -y

              yum install -y httpd

              systemctl start httpd

              systemctl enable httpd

              echo "<h1>Hello from Web Server $(hostname -f)</h1>" > /var/www/html/index.html

              EOF



  tags = {

    Name = "webapp-ec2-${count.index + 1}"

  }

}



# ------------------------------------------------------------------------------

# Load Balancer (ALB)

# ------------------------------------------------------------------------------



resource "aws_lb" "main" {

  name               = "webapp-alb"

  internal           = false

  load_balancer_type = "application"

  security_groups    = [aws_security_group.alb.id]

  subnets            = aws_subnet.public[*].id



  tags = {

    Name = "webapp-alb"

  }

}



resource "aws_lb_target_group" "main" {

  name     = "webapp-tg"

  port     = 80

  protocol = "HTTP"

  vpc_id   = aws_vpc.main.id



  health_check {

    path                = "/"

    interval            = 30

    timeout             = 5

    healthy_threshold   = 2

    unhealthy_threshold = 2

  }



  tags = {

    Name = "webapp-tg"

  }

}



resource "aws_lb_target_group_attachment" "web" {

  count            = 2

  target_group_arn = aws_lb_target_group.main.arn

  target_id        = aws_instance.web[count.index].id

  port             = 80

}



resource "aws_lb_listener" "main" {

  load_balancer_arn = aws_lb.main.arn

  port              = 80

  protocol          = "HTTP"



  default_action {

    type             = "forward"

    target_group_arn = aws_lb_target_group.main.arn

  }

}



# ------------------------------------------------------------------------------

# Database (RDS)

# ------------------------------------------------------------------------------



resource "aws_db_subnet_group" "main" {

  name       = "webapp-db-subnet-group"

  subnet_ids = aws_subnet.public[*].id



  tags = {

    Name = "webapp-db-subnet-group"

  }

}



resource "aws_db_instance" "main" {

  identifier           = "webapp-db"

  allocated_storage    = 20

  storage_type         = "gp2"

  engine               = "mysql"

  engine_version       = "8.0"

  instance_class       = "db.t3.micro"

  db_name              = "webappdb"

  username             = "admin"

  password             = "ChangeMe123!" # WARNING: Replace with a secure password or use AWS Secrets Manager

  parameter_group_name = "default.mysql8.0"

  skip_final_snapshot  = true

  

  db_subnet_group_name   = aws_db_subnet_group.main.name

  vpc_security_group_ids = [aws_security_group.db.id]

  

  # Keep this false for security. EC2 can still reach it via the VPC private network.

  publicly_accessible    = false 



  tags = {

    Name = "webapp-db"

  }

}



# ------------------------------------------------------------------------------

# Outputs

# ------------------------------------------------------------------------------



output "load_balancer_dns" {

  description = "The DNS name of the Load Balancer. Access your app via http://<this-value>"

  value       = "http://${aws_lb.main.dns_name}"

}



output "database_endpoint" {

  description = "The connection endpoint for the RDS database"

  value       = aws_db_instance.main.endpoint

}



output "ec2_instance_ids" {

  description = "The IDs of the launched EC2 instances"

  value       = aws_instance.web[*].id

}