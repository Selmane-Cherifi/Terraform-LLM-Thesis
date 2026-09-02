terraform {

  required_version = ">= 1.0.0"

  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

  }

}



# Configure the AWS Provider targeted at Ireland

provider "aws" {

  region = "eu-west-1"

}



# Fetch available Availability Zones in Ireland

data "aws_availability_zones" "available" {

  state = "available"

}



# Fetch the latest Amazon Linux 2023 AMI

data "aws_ami" "amazon_linux" {

  most_recent = true

  owners      = ["amazon"]

  filter {

    name   = "name"

    values = ["al2023-ami-2023.*-x86_64"]

  }

}



# ==========================================

# NETWORKING (VPC, Subnets, Routing)

# ==========================================



resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name = "main-vpc"

  }

}



resource "aws_internet_gateway" "gw" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "main-igw"

  }

}



# Public Subnets for ALB and EC2

resource "aws_subnet" "public" {

  count                   = 2

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.${count.index}.0/24"

  availability_zone       = data.aws_availability_zones.available.names[count.index]

  map_public_ip_on_launch = true



  tags = {

    Name = "public-subnet-${count.index + 1}"

  }

}



# Private Subnets for RDS

resource "aws_subnet" "private" {

  count             = 2

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.${count.index + 10}.0/24"

  availability_zone = data.aws_availability_zones.available.names[count.index]



  tags = {

    Name = "private-subnet-${count.index + 1}"

  }

}



resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.gw.id

  }



  tags = {

    Name = "public-route-table"

  }

}



resource "aws_route_table_association" "public" {

  count          = 2

  subnet_id      = aws_subnet.public[count.index].id

  route_table_id = aws_route_table.public.id

}



# ==========================================

# SECURITY GROUPS

# ==========================================



# ALB Security Group (Internet -> ALB)

resource "aws_security_group" "alb" {

  name        = "alb-sg"

  description = "Allow inbound HTTP traffic from internet"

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

}



# EC2 Security Group (ALB -> EC2)

resource "aws_security_group" "web" {

  name        = "web-sg"

  description = "Allow inbound traffic from ALB only"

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

}



# RDS Database Security Group (EC2 -> RDS)

resource "aws_security_group" "db" {

  name        = "db-sg"

  description = "Allow inbound traffic from EC2 web instances"

  vpc_id      = aws_vpc.main.id



  ingress {

    from_port       = 3306

    to_port         = 3306

    protocol        = "tcp"

    security_groups = [aws_security_group.web.id]

  }



  egress {

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }

}



# ==========================================

# COMPUTE (EC2 Instances)

# ==========================================



resource "aws_instance" "web" {

  count                  = 2

  ami                    = data.aws_ami.amazon_linux.id

  instance_type          = "t3.micro"

  subnet_id              = aws_subnet.public[count.index].id

  vpc_security_group_ids = [aws_security_group.web.id]



  # Bootstrap script to install Apache and create a simple home page

  user_data = <<-EOF

              #!/bin/bash

              dnf update -y

              dnf install -y httpd

              systemctl start httpd

              systemctl enable httpd

              echo "<h1>Hello World from Web Server ${count.index + 1}</h1>" > /var/www/html/index.html

              EOF



  tags = {

    Name = "web-server-${count.index + 1}"

  }

}



# ==========================================

# LOAD BALANCER (ALB)

# ==========================================



resource "aws_lb" "web" {

  name               = "web-alb"

  internal           = false

  load_balancer_type = "application"

  security_groups    = [aws_security_group.alb.id]

  subnets            = aws_subnet.public[*].id



  tags = {

    Name = "web-alb"

  }

}



resource "aws_lb_target_group" "web" {

  name     = "web-tg"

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



resource "aws_lb_target_group_attachment" "web" {

  count            = 2

  target_group_arn = aws_lb_target_group.web.arn

  target_id        = aws_instance.web[count.index].id

  port             = 80

}



# ==========================================

# DATABASE (RDS MySQL)

# ==========================================



resource "aws_db_subnet_group" "db" {

  name       = "main-db-subnet-group"

  subnet_ids = aws_subnet.private[*].id



  tags = {

    Name = "DB subnet group"

  }

}



resource "aws_db_instance" "db" {

  allocated_storage      = 20

  max_allocated_storage  = 100

  engine                 = "mysql"

  engine_version         = "8.0"

  instance_class         = "db.t4g.micro"

  db_name                = "myappdb"

  username               = "admin"

  password               = "SuperSecretPassword123!" # Change this or use variables in production

  parameter_group_name   = "default.mysql8.0"

  db_subnet_group_name   = aws_db_subnet_group.db.name

  vpc_security_group_ids = [aws_security_group.db.id]

  skip_final_snapshot    = true



  tags = {

    Name = "web-app-db"

  }

}



# ==========================================

# OUTPUTS

# ==========================================



output "alb_dns_name" {

  description = "The public URL used to access your web application."

  value       = aws_lb.web.dns_name

}



output "database_endpoint" {

  description = "The connection endpoint for the RDS database."

  value       = aws_db_instance.db.endpoint

}