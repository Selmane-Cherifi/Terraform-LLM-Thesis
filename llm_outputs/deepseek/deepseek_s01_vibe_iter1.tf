terraform {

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



# ---------- Networking ----------



data "aws_availability_zones" "available" {

  state = "available"

}



resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_support   = true

  enable_dns_hostnames = true



  tags = {

    Name = "webapp-vpc"

  }

}



# Internet Gateway for public subnets

resource "aws_internet_gateway" "igw" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "webapp-igw"

  }

}



# Public subnets (for ALB and NAT Gateway)

resource "aws_subnet" "public" {

  count                   = 2

  vpc_id                  = aws_vpc.main.id

  cidr_block              = cidrsubnet(aws_vpc.main.cidr_block, 8, count.index)

  availability_zone       = data.aws_availability_zones.available.names[count.index]

  map_public_ip_on_launch = true



  tags = {

    Name = "webapp-public-${count.index + 1}"

  }

}



# Private subnets (for EC2 and RDS)

resource "aws_subnet" "private" {

  count             = 2

  vpc_id            = aws_vpc.main.id

  cidr_block        = cidrsubnet(aws_vpc.main.cidr_block, 8, count.index + 10)

  availability_zone = data.aws_availability_zones.available.names[count.index]



  tags = {

    Name = "webapp-private-${count.index + 1}"

  }

}



# Elastic IP for NAT Gateway

resource "aws_eip" "nat" {

  domain = "vpc"

}



# NAT Gateway in the first public subnet

resource "aws_nat_gateway" "nat" {

  allocation_id = aws_eip.nat.id

  subnet_id     = aws_subnet.public[0].id



  tags = {

    Name = "webapp-nat"

  }

}



# Route table for public subnets (routes to Internet Gateway)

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



# Association: public route table → public subnets

resource "aws_route_table_association" "public" {

  count          = 2

  subnet_id      = aws_subnet.public[count.index].id

  route_table_id = aws_route_table.public.id

}



# Route table for private subnets (routes to NAT Gateway)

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



# Association: private route table → private subnets

resource "aws_route_table_association" "private" {

  count          = 2

  subnet_id      = aws_subnet.private[count.index].id

  route_table_id = aws_route_table.private.id

}



# ---------- Security Groups ----------



# ALB security group – allows HTTP from anywhere

resource "aws_security_group" "alb" {

  name        = "webapp-alb-sg"

  description = "Security group for ALB"

  vpc_id      = aws_vpc.main.id



  ingress {

    description = "HTTP from internet"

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



# EC2 security group – allows HTTP only from ALB, and all outbound

resource "aws_security_group" "ec2" {

  name        = "webapp-ec2-sg"

  description = "Security group for EC2 instances"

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



# RDS security group – allows MySQL from EC2 instances

resource "aws_security_group" "rds" {

  name        = "webapp-rds-sg"

  description = "Security group for RDS"

  vpc_id      = aws_vpc.main.id



  ingress {

    description     = "MySQL from EC2"

    from_port       = 3306

    to_port         = 3306

    protocol        = "tcp"

    security_groups = [aws_security_group.ec2.id]

  }



  tags = {

    Name = "webapp-rds-sg"

  }

}



# ---------- Application Load Balancer ----------



resource "aws_lb" "web" {

  name               = "webapp-alb"

  internal           = false

  load_balancer_type = "application"

  security_groups    = [aws_security_group.alb.id]

  subnets            = aws_subnet.public[*].id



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

    interval            = 30

    timeout             = 5

    healthy_threshold   = 2

    unhealthy_threshold = 2

    matcher             = "200"

  }



  tags = {

    Name = "webapp-tg"

  }

}



resource "aws_lb_listener" "web" {

  load_balancer_arn = aws_lb.web.arn

  port              = 80

  protocol          = "HTTP"



  default_action {

    type             = "forward"

    target_group_arn = aws_lb_target_group.web.arn

  }

}



# ---------- RDS Database ----------



resource "random_password" "db_master" {

  length  = 20

  special = false

}



resource "aws_db_subnet_group" "db" {

  name       = "webapp-db-subnet-group"

  subnet_ids = aws_subnet.private[*].id



  tags = {

    Name = "webapp-db-subnet-group"

  }

}



resource "aws_db_instance" "web" {

  identifier             = "webapp-db"

  engine                 = "mysql"

  engine_version         = "8.0"

  instance_class         = "db.t3.micro"

  allocated_storage      = 20

  storage_encrypted      = true

  db_name                = "webappdb"

  username               = "admin"

  password               = random_password.db_master.result

  port                   = 3306

  db_subnet_group_name   = aws_db_subnet_group.db.name

  vpc_security_group_ids = [aws_security_group.rds.id]

  skip_final_snapshot    = true



  tags = {

    Name = "webapp-db"

  }

}



# ---------- EC2 Instances ----------



data "aws_ami" "amazon_linux_2" {

  most_recent = true

  owners      = ["amazon"]



  filter {

    name   = "name"

    values = ["amzn2-ami-hvm-*-x86_64-gp2"]

  }

}



resource "aws_instance" "web" {

  count                  = 2

  ami                    = data.aws_ami.amazon_linux_2.id

  instance_type          = "t2.micro"

  subnet_id              = aws_subnet.private[count.index].id

  vpc_security_group_ids = [aws_security_group.ec2.id]



  user_data = <<-EOF

    #!/bin/bash

    yum update -y

    yum install -y httpd

    systemctl start httpd

    systemctl enable httpd

    echo "<h1>Hello from $(hostname -f)</h1>" > /var/www/html/index.html

  EOF



  tags = {

    Name = "webapp-ec2-${count.index + 1}"

  }

}



# Attach instances to the ALB target group

resource "aws_lb_target_group_attachment" "web" {

  count            = 2

  target_group_arn = aws_lb_target_group.web.arn

  target_id        = aws_instance.web[count.index].id

  port             = 80

}



# ---------- Outputs ----------



output "alb_dns_name" {

  description = "DNS name of the Application Load Balancer"

  value       = aws_lb.web.dns_name

}



output "rds_endpoint" {

  description = "RDS endpoint (hostname)"

  value       = aws_db_instance.web.address

}



output "rds_port" {

  description = "RDS port"

  value       = aws_db_instance.web.port

}



output "rds_database_name" {

  description = "Name of the database"

  value       = aws_db_instance.web.db_name

}



output "rds_master_password" {

  description = "Master password for RDS (sensitive)"

  value       = random_password.db_master.result

  sensitive   = true

}