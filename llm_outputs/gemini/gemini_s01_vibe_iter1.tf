# 1. Terraform & Provider Configuration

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



# 2. VPC & Networking Infrastructure

resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name = "web-app-vpc"

  }

}



resource "aws_internet_gateway" "igw" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "web-app-igw"

  }

}



# Public Subnets (for Load Balancer)

resource "aws_subnet" "public_1" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.1.0/24"

  availability_zone = "eu-west-1a"

  map_public_ip_on_launch = true



  tags = {

    Name = "public-subnet-1a"

  }

}



resource "aws_subnet" "public_2" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.2.0/24"

  availability_zone = "eu-west-1b"

  map_public_ip_on_launch = true



  tags = {

    Name = "public-subnet-1b"

  }

}



# Private Subnets (for EC2 App Tier & RDS)

resource "aws_subnet" "private_1" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.10.0/24"

  availability_zone = "eu-west-1a"



  tags = {

    Name = "private-subnet-1a"

  }

}



resource "aws_subnet" "private_2" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.11.0/24"

  availability_zone = "eu-west-1b"



  tags = {

    Name = "private-subnet-1b"

  }

}



# Routing for Public Subnets

resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.igw.id

  }



  tags = {

    Name = "public-route-table"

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





# 3. Security Groups

# ALB Security Group (Publicly Accessible)

resource "aws_security_group" "alb" {

  name        = "alb-security-group"

  description = "Allow inbound HTTP traffic from world"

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



# EC2 Security Group (Restricted to ALB Traffic)

resource "aws_security_group" "ec2" {

  name        = "ec2-security-group"

  description = "Allow inbound HTTP traffic from ALB only"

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



# RDS Security Group (Restricted to EC2 Traffic)

resource "aws_security_group" "rds" {

  name        = "rds-security-group"

  description = "Allow inbound MySQL traffic from EC2 instances"

  vpc_id      = aws_vpc.main.id



  ingress {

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

}





# 4. Load Balancer Setup

resource "aws_lb" "web_alb" {

  name               = "web-application-alb"

  internal           = false

  load_balancer_type = "application"

  security_groups    = [aws_security_group.alb.id]

  subnets            = [aws_subnet.public_1.id, aws_subnet.public_2.id]



  tags = {

    Name = "web-alb"

  }

}



resource "aws_lb_target_group" "web_tg" {

  name     = "web-app-target-group"

  port     = 80

  protocol = "HTTP"

  vpc_id   = aws_vpc.main.id



  health_check {

    path                = "/"

    port                = "80"

    protocol            = "HTTP"

    healthy_threshold   = 3

    unhealthy_threshold = 3

    timeout             = 5

    interval            = 30

  }

}



resource "aws_lb_listener" "http" {

  load_balancer_arn = aws_lb.web_alb.arn

  port              = "80"

  protocol          = "HTTP"



  default_action {

    type             = "forward"

    target_group_arn = aws_lb_target_group.web_tg.arn

  }

}





# 5. EC2 Instances (Web Servers)

# Fetching the latest Amazon Linux 2023 AMI

data "aws_ami" "amazon_linux" {

  most_recent = true

  owners      = ["amazon"]



  filter {

    name   = "name"

    values = ["al2023-ami-2023.*-x86_64"]

  }

}



resource "aws_instance" "web_server_1" {

  ami                    = data.aws_ami.amazon_linux.id

  instance_type          = "t3.micro"

  subnet_id              = aws_subnet.private_1.id

  vpc_security_group_ids = [aws_security_group.ec2.id]



  user_data = <<-EOF

              #!/bin/bash

              dnf update -y

              dnf install -y httpd

              systemctl start httpd

              systemctl enable httpd

              echo "<h1>Hello World from Web Server Zone A</h1>" > /var/amzn/html/index.html # Fallback path check

              echo "<h1>Hello World from Web Server Zone A</h1>" > /var/www/html/index.html

              EOF



  tags = {

    Name = "web-server-1a"

  }

}



resource "aws_instance" "web_server_2" {

  ami                    = data.aws_ami.amazon_linux.id

  instance_type          = "t3.micro"

  subnet_id              = aws_subnet.private_2.id

  vpc_security_group_ids = [aws_security_group.ec2.id]



  user_data = <<-EOF

              #!/bin/bash

              dnf update -y

              dnf install -y httpd

              systemctl start httpd

              systemctl enable httpd

              echo "<h1>Hello World from Web Server Zone B</h1>" > /var/www/html/index.html

              EOF



  tags = {

    Name = "web-server-1b"

  }

}



# Attach instances to the Target Group

resource "aws_lb_target_group_attachment" "app_attach_1" {

  target_group_arn = aws_lb_target_group.web_tg.arn

  target_id        = aws_instance.web_server_1.id

  port             = 80

}



resource "aws_lb_target_group_attachment" "app_attach_2" {

  target_group_arn = aws_lb_target_group.web_tg.arn

  target_id        = aws_instance.web_server_2.id

  port             = 80

}





# 6. Database (RDS Instance)

resource "aws_db_subnet_group" "rds_subnet_group" {

  name       = "main-rds-subnet-group"

  subnet_ids = [aws_subnet.private_1.id, aws_subnet.private_2.id]



  tags = {

    Name = "rds-subnet-group"

  }

}



resource "aws_db_instance" "database" {

  allocated_storage      = 20

  max_allocated_storage  = 100

  db_name                = "webappdb"

  engine                 = "mysql"

  engine_version         = "8.0"

  instance_class         = "db.t3.micro"

  username               = "dbadmin"

  password               = "SuperSecretPassword123!" # Change this in production or use variables

  db_subnet_group_name   = aws_db_subnet_group.rds_subnet_group.name

  vpc_security_group_ids = [aws_security_group.rds.id]

  skip_final_snapshot    = true



  tags = {

    Name = "web-app-mysql"

  }

}





# 7. Outputs

output "alb_dns_name" {

  description = "The public DNS name of the Application Load Balancer to access your application."

  value       = aws_lb.web_alb.dns_name

}