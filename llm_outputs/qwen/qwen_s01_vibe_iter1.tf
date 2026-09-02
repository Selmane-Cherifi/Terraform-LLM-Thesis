# ==============================================================================

# Provider Configuration

# ==============================================================================

provider "aws" {

  region = "eu-west-1"

}



# ==============================================================================

# Data Sources

# ==============================================================================

data "aws_ami" "amazon_linux_2" {

  most_recent = true

  owners      = ["amazon"]



  filter {

    name   = "name"

    values = ["amzn2-ami-hvm-*-x86_64-gp2"]

  }

}



# ==============================================================================

# VPC & Networking

# ==============================================================================

resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_support   = true

  enable_dns_hostnames = true



  tags = {

    Name = "webapp-vpc"

  }

}



# Public Subnets (for ALB and EC2)

resource "aws_subnet" "public_1" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.1.0/24"

  availability_zone       = "eu-west-1a"

  map_public_ip_on_launch = true



  tags = {

    Name = "public-subnet-1a"

  }

}



resource "aws_subnet" "public_2" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.2.0/24"

  availability_zone       = "eu-west-1b"

  map_public_ip_on_launch = true



  tags = {

    Name = "public-subnet-1b"

  }

}



# Private Subnets (for RDS)

resource "aws_subnet" "private_1" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.3.0/24"

  availability_zone = "eu-west-1a"



  tags = {

    Name = "private-subnet-1a"

  }

}



resource "aws_subnet" "private_2" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.4.0/24"

  availability_zone = "eu-west-1b"



  tags = {

    Name = "private-subnet-1b"

  }

}



# Internet Gateway

resource "aws_internet_gateway" "main" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "webapp-igw"

  }

}



# Public Route Table

resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.main.id

  }



  tags = {

    Name = "public-rt"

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



# ==============================================================================

# Security Groups

# ==============================================================================

# ALB Security Group: Allow HTTP from anywhere

resource "aws_security_group" "alb" {

  name        = "alb-sg"

  description = "Allow HTTP inbound to ALB"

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

    Name = "alb-sg"

  }

}



# EC2 Security Group: Allow HTTP only from the ALB

resource "aws_security_group" "ec2" {

  name        = "ec2-sg"

  description = "Allow HTTP from ALB"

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

    Name = "ec2-sg"

  }

}



# RDS Security Group: Allow PostgreSQL only from EC2 instances

resource "aws_security_group" "rds" {

  name        = "rds-sg"

  description = "Allow PostgreSQL from EC2"

  vpc_id      = aws_vpc.main.id



  ingress {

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

    Name = "rds-sg"

  }

}



# ==============================================================================

# Compute (EC2 Instances)

# ==============================================================================

resource "aws_instance" "web" {

  count                  = 2

  ami                    = data.aws_ami.amazon_linux_2.id

  instance_type          = "t3.micro"

  subnet_id              = count.index == 0 ? aws_subnet.public_1.id : aws_subnet.public_2.id

  vpc_security_group_ids = [aws_security_group.ec2.id]



  user_data = <<-EOF

              #!/bin/bash

              yum update -y

              yum install -y httpd

              systemctl start httpd

              systemctl enable httpd

              echo "<h1>Hello from Web Server ${count.index + 1} in eu-west-1</h1>" > /var/www/html/index.html

              EOF



  tags = {

    Name = "web-server-${count.index + 1}"

  }

}



# ==============================================================================

# Load Balancer

# ==============================================================================

resource "aws_lb_target_group" "web" {

  name     = "web-tg"

  port     = 80

  protocol = "HTTP"

  vpc_id   = aws_vpc.main.id



  health_check {

    path                = "/"

    healthy_threshold   = 2

    unhealthy_threshold = 2

    timeout             = 3

    interval            = 10

    matcher             = "200"

  }

}



resource "aws_lb_target_group_attachment" "web" {

  count            = 2

  target_group_arn = aws_lb_target_group.web.arn

  target_id        = aws_instance.web[count.index].id

  port             = 80

}



resource "aws_lb" "main" {

  name               = "webapp-alb"

  internal           = false

  load_balancer_type = "application"

  security_groups    = [aws_security_group.alb.id]

  subnets            = [aws_subnet.public_1.id, aws_subnet.public_2.id]



  tags = {

    Name = "webapp-alb"

  }

}



resource "aws_lb_listener" "front_end" {

  load_balancer_arn = aws_lb.main.arn

  port              = "80"

  protocol          = "HTTP"



  default_action {

    type             = "forward"

    target_group_arn = aws_lb_target_group.web.arn

  }

}



# ==============================================================================

# Database (RDS)

# ==============================================================================

resource "aws_db_subnet_group" "main" {

  name       = "webapp-db-subnet-group"

  subnet_ids = [aws_subnet.private_1.id, aws_subnet.private_2.id]



  tags = {

    Name = "webapp-db-subnet-group"

  }

}



resource "aws_db_instance" "main" {

  identifier           = "webapp-db"

  allocated_storage    = 20

  engine               = "postgres"

  engine_version       = "15"

  instance_class       = "db.t3.micro"

  db_name              = "webappdb"

  username             = "dbadmin"

  # NOTE: In a production environment, manage this password using AWS Secrets Manager

  password             = "SuperSecretPassword123!" 

  parameter_group_name = "default.postgres15"

  skip_final_snapshot  = true

  

  vpc_security_group_ids = [aws_security_group.rds.id]

  db_subnet_group_name   = aws_db_subnet_group.main.name

  publicly_accessible    = false



  tags = {

    Name = "webapp-db"

  }

}



# ==============================================================================

# Outputs

# ==============================================================================

output "alb_dns_name" {

  description = "The DNS name of the Application Load Balancer. Access your app here."

  value       = "http://${aws_lb.main.dns_name}"

}



output "rds_endpoint" {

  description = "The connection endpoint for the RDS PostgreSQL instance"

  value       = aws_db_instance.main.endpoint

}