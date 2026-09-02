terraform {

  required_version = ">= 1.5.0"



  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 6.0"

    }

    random = {

      source  = "hashicorp/random"

      version = "~> 3.6"

    }

  }

}



provider "aws" {

  region = "eu-west-1"

}



data "aws_availability_zones" "available" {

  state = "available"

}



data "aws_ssm_parameter" "al2023_ami" {

  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-6.1-x86_64"

}



locals {

  name = "basic-webapp"

  azs  = slice(data.aws_availability_zones.available.names, 0, 2)

}



resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name = "${local.name}-vpc"

  }

}



resource "aws_internet_gateway" "main" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "${local.name}-igw"

  }

}



resource "aws_subnet" "public" {

  count                   = 2

  vpc_id                  = aws_vpc.main.id

  cidr_block              = cidrsubnet(aws_vpc.main.cidr_block, 8, count.index)

  availability_zone       = local.azs[count.index]

  map_public_ip_on_launch = true



  tags = {

    Name = "${local.name}-public-${count.index + 1}"

  }

}



resource "aws_subnet" "private" {

  count             = 2

  vpc_id            = aws_vpc.main.id

  cidr_block        = cidrsubnet(aws_vpc.main.cidr_block, 8, count.index + 10)

  availability_zone = local.azs[count.index]



  tags = {

    Name = "${local.name}-private-${count.index + 1}"

  }

}



resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "${local.name}-public-rt"

  }

}



resource "aws_route" "public_internet_access" {

  route_table_id         = aws_route_table.public.id

  destination_cidr_block = "0.0.0.0/0"

  gateway_id             = aws_internet_gateway.main.id

}



resource "aws_route_table_association" "public" {

  count          = 2

  subnet_id      = aws_subnet.public[count.index].id

  route_table_id = aws_route_table.public.id

}



resource "aws_security_group" "alb" {

  name        = "${local.name}-alb-sg"

  description = "Allow public HTTP to the ALB"

  vpc_id      = aws_vpc.main.id



  ingress {

    description = "HTTP from the internet"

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

  description = "Allow app traffic only from the ALB"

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

  description = "Allow PostgreSQL only from the app tier"

  vpc_id      = aws_vpc.main.id



  ingress {

    description     = "PostgreSQL from app tier"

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

  subnets            = aws_subnet.public[*].id



  tags = {

    Name = "${local.name}-alb"

  }

}



resource "aws_lb_target_group" "app" {

  name        = "${local.name}-tg"

  port        = 80

  protocol    = "HTTP"

  vpc_id      = aws_vpc.main.id

  target_type = "instance"



  health_check {

    enabled             = true

    protocol            = "HTTP"

    path                = "/"

    matcher             = "200"

    interval            = 30

    timeout             = 5

    healthy_threshold   = 2

    unhealthy_threshold = 3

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

  image_id      = data.aws_ssm_parameter.al2023_ami.value

  instance_type = "t3.micro"



  vpc_security_group_ids = [aws_security_group.app.id]



  user_data = base64encode(<<-EOT

    #!/bin/bash

    set -euxo pipefail



    dnf update -y

    dnf install -y httpd



    DB_HOST='${aws_db_instance.main.address}'

    DB_PORT='${aws_db_instance.main.port}'



    cat > /var/www/html/index.html <<HTML

    <!doctype html>

    <html>

      <head>

        <meta charset="utf-8">

        <title>Basic AWS Web App</title>

      </head>

      <body>

        <h1>It works</h1>

        <p>Instance hostname: $(hostname)</p>

        <p>Database endpoint: ${aws_db_instance.main.address}:${aws_db_instance.main.port}</p>

        <p>Region: eu-west-1</p>

      </body>

    </html>

    HTML



    systemctl enable httpd

    systemctl restart httpd

  EOT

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

      Name = "${local.name}-app"

    }

  }

}



resource "aws_autoscaling_group" "app" {

  name                = "${local.name}-asg"

  min_size            = 2

  max_size            = 3

  desired_capacity    = 2

  health_check_type   = "ELB"

  health_check_grace_period = 120

  vpc_zone_identifier = aws_subnet.public[*].id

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



resource "random_password" "db" {

  length           = 24

  special          = true

  override_special = "_%@-"

}



resource "aws_db_subnet_group" "main" {

  name       = "${local.name}-db-subnets"

  subnet_ids = aws_subnet.private[*].id



  tags = {

    Name = "${local.name}-db-subnets"

  }

}



resource "aws_db_instance" "main" {

  identifier = "${local.name}-db"



  engine         = "postgres"

  instance_class = "db.t3.micro"

  allocated_storage = 20

  storage_type      = "gp3"



  db_name  = "appdb"

  username = "appuser"

  password = random_password.db.result

  port     = 5432



  db_subnet_group_name   = aws_db_subnet_group.main.name

  vpc_security_group_ids  = [aws_security_group.db.id]

  publicly_accessible     = false

  multi_az                = false

  storage_encrypted       = true

  apply_immediately       = true

  auto_minor_version_upgrade = true

  backup_retention_period  = 7



  skip_final_snapshot = true

  deletion_protection  = false



  tags = {

    Name = "${local.name}-db"

  }

}



output "alb_dns_name" {

  value = aws_lb.app.dns_name

}



output "app_url" {

  value = "http://${aws_lb.app.dns_name}"

}



output "db_endpoint" {

  value = aws_db_instance.main.address

}



output "db_port" {

  value = aws_db_instance.main.port

}



output "db_username" {

  value = aws_db_instance.main.username

}