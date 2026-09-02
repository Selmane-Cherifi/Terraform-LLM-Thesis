# --- Provider Configuration ---

terraform {

  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

  }

}



provider "aws" {

  region = "us-east-1" # Change to your preferred region

}



# --- Networking (VPC & Subnets) ---

# RDS Multi-AZ requires at least two subnets in different Availability Zones



resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name = "rds-primary-vpc"

  }

}



resource "aws_subnet" "subnet_a" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.1.0/24"

  availability_zone = "us-east-1a"



  tags = {

    Name = "rds-subnet-a"

  }

}



resource "aws_subnet" "subnet_b" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.2.0/24"

  availability_zone = "us-east-1b"



  tags = {

    Name = "rds-subnet-b"

  }

}



# --- RDS DB Subnet Group ---

resource "aws_db_subnet_group" "main" {

  name       = "main-db-subnet-group"

  subnet_ids = [aws_subnet.subnet_a.id, aws_subnet.subnet_b.id]



  tags = {

    Name = "Main DB Subnet Group"

  }

}



# --- Security Group ---

# Restricts access to the database (adjust cidr_blocks to your application's IP/VPC)

resource "aws_security_group" "rds_sg" {

  name        = "rds-postgres-sg"

  description = "Allow inbound PostgreSQL traffic"

  vpc_id      = aws_vpc.main.id



  ingress {

    description = "PostgreSQL port"

    from_port   = 5432

    to_port     = 5432

    protocol    = "tcp"

    cidr_blocks = ["10.0.0.0/16"] # Restricted to internal VPC traffic for security

  }



  egress {

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }



  tags = {

    Name = "rds-postgres-sg"

  }

}



# --- RDS PostgreSQL Instance ---

resource "aws_db_instance" "postgres" {

  identifier           = "production-postgres-db"

  allocated_storage     = 20

  max_allocated_storage = 100 # Enables storage autoscaling for reliability

  engine               = "postgres"

  engine_version       = "16.1" # Uses a modern, stable PostgreSQL version

  instance_class       = "db.t4g.medium" # Burstables are great, upgrade to db.m6g for heavy production



  db_name  = "mydatabase"

  username = "db_admin"

  password = "SuperSecretSecurePassword2026!" # In production, use secret managers (e.g., AWS Secrets Manager)



  db_subnet_group_name   = aws_db_subnet_group.main.name

  vpc_security_group_ids = [aws_security_group.rds_sg.id]

  

  # Reliability Features

  multi_az            = true  # Creates a hot standby in a second AZ for high availability

  skip_final_snapshot = false # Ensures a backup is made if the DB is ever destroyed

  final_snapshot_identifier = "production-postgres-db-final-snapshot"

  

  # Backups & Maintenance

  backup_retention_period = 7  # Retains daily automated backups for 7 days

  backup_window           = "03:00-04:00" # UTC time window for backups

  maintenance_window      = "Mon:04:30-Mon:05:30"



  # Encryption at rest

  storage_encrypted = true



  tags = {

    Environment = "Production"

    ManagedBy   = "Terraform"

  }

}



# --- Outputs ---

output "rds_endpoint" {

  description = "The connection endpoint for the PostgreSQL database"

  value       = aws_db_instance.postgres.endpoint

}