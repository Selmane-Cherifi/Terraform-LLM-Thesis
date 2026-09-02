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



# ==============================================================================

# Data Sources

# ==============================================================================



data "aws_availability_zones" "available" {

  state = "available"

}



data "aws_ami" "amazon_linux" {

  most_recent = true

  owners      = ["amazon"]

  filter {

    name   = "name"

    values = ["amzn2-ami-hvm-*-x86_64-gp2"]

  }

}



# ==============================================================================

# Networking (VPC, Subnets, IGW, Route Tables)

# ==============================================================================



resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true

  tags = {

    Name = "basic-webapp-vpc"

  }

}



resource "aws_internet_gateway" "main" {

  vpc_id = aws_vpc.main.id

  tags = {

    Name = "basic-webapp-igw"

  }

}



resource "aws_subnet" "public" {

  count                   = 2

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.${count.index + 1}.0/24"

  availability_zone       = data.aws_availability_zones.available.names[count.index]

  map_public_ip_on_launch = true

  tags = {

    Name = "public-subnet-${count.index + 1}"

  }

}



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



resource "aws_route_table_association" "public" {

  count          = 2

  subnet_id      = aws_subnet.public[count.index].id

  route_table_id = aws_route_table.public.id

}



# ==============================================================================

# Security Groups

# ==============================================================================



resource "aws_security_group" "alb" {

  name        = "alb-sg"

  description = "Allow HTTP traffic from the internet to the ALB"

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



resource "aws_security_group" "ec2" {

  name        = "ec2-sg"

  description = "Allow HTTP traffic from the ALB to EC2 instances"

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



resource "aws_security_group" "rds" {

  name        = "rds-sg"

  description = "Allow MySQL traffic from EC2 instances to RDS"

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



# ==============================================================================

# Load Balancer

# ==============================================================================



resource "aws_lb" "main" {

  name               = "webapp-alb"

  internal           = false

  load_balancer_type = "application"

  security_groups    = [aws_security_group.alb.id]

  subnets            = aws_subnet.public[*].id

}



resource "aws_lb_target_group" "main" {

  name     = "webapp-tg"

  port     = 80

  protocol = "HTTP"

  vpc_id   = aws_vpc.main.id



  health_check {

    path                = "/"

    port                = "80"

    healthy_threshold   = 2

    unhealthy_threshold = 2

    timeout             = 3

    interval            = 10

  }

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



# ==============================================================================

# Compute (EC2 via Auto Scaling Group)

# ==============================================================================



resource "aws_launch_template" "web" {

  name_prefix   = "webapp-lt-"

  image_id      = data.aws_ami.amazon_linux.id

  instance_type = "t3.micro"

  

  vpc_security_group_ids = [aws_security_group.ec2.id]



  user_data = base64encode(<<-EOF

      #!/bin/bash

      yum update -y

      yum install -y httpd

      systemctl start httpd

      systemctl enable httpd

      # Fetch the local IP to display which instance is serving the request

      INSTANCE_IP=$(curl -s http://169.254.169.254/latest/meta-data/local-ipv4)

      echo "<h1>Hello from Web App! Instance IP: $INSTANCE_IP</h1>" > /var/www/html/index.html

    EOF

  )

}



resource "aws_autoscaling_group" "web" {

  name                = "webapp-asg"

  vpc_zone_identifier = aws_subnet.public[*].id

  target_group_arns   = [aws_lb_target_group.main.arn]

  health_check_type   = "ELB"

  min_size            = 2

  max_size            = 2

  desired_capacity    = 2



  launch_template {

    id      = aws_launch_template.web.id

    version = "$Latest"

  }

}



# ==============================================================================

# Database (RDS)

# ==============================================================================



resource "aws_db_subnet_group" "main" {

  name       = "webapp-rds-subnet-group"

  subnet_ids = aws_subnet.public[*].id

  

  tags = {

    Name = "webapp-rds-subnet-group"

  }

}



resource "aws_db_instance" "main" {

  identifier           = "webapp-db"

  allocated_storage    = 20

  engine               = "mysql"

  engine_version       = "8.0"

  instance_class       = "db.t3.micro"

  db_name              = "webappdb"

  username             = "admin"

  password             = "ChangeMeInProduction123!" # Use AWS Secrets Manager in production

  parameter_group_name = "default.mysql8.0"

  

  skip_final_snapshot  = true

  publicly_accessible  = false # Cannot be reached directly from the internet

  

  vpc_security_group_ids = [aws_security_group.rds.id]

  db_subnet_group_name   = aws_db_subnet_group.main.name



  tags = {

    Name = "webapp-database"

  }

}



# ==============================================================================

# Outputs

# ==============================================================================



output "alb_dns_name" {

  description = "The DNS name of the Load Balancer. Access your app via http://<this-value>"

  value       = "http://${aws_lb.main.dns_name}"

}



output "rds_endpoint" {

  description = "The connection endpoint for the RDS instance (accessible only from within the VPC)"

  value       = aws_db_instance.main.endpoint

}



output "rds_username" {

  description = "The master username for the RDS instance"

  value       = aws_db_instance.main.username

  sensitive   = true

}