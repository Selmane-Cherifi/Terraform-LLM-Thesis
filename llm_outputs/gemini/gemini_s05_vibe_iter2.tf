# 1. Specify the Terraform Provider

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



# ==========================================

# NETWORK NETWORKING (VPC, Subnets, etc.)

# ==========================================



# Create a VPC for network isolation

resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name = "rds-production-vpc"

  }

}



# Create two private subnets in different Availability Zones for Multi-AZ redundancy

resource "aws_subnet" "private_1" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.1.0/24"

  availability_zone = "us-east-1a"



  tags = {

    Name = "rds-private-subnet-1"

  }

}



resource "aws_subnet" "private_2" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.2.0/24"

  availability_zone = "us-east-1b"



  tags = {

    Name = "rds-private-subnet-2"

  }

}



# DB Subnet Group tells RDS which subnets it can use

resource "aws_db_subnet_group" "db_subnets" {

  name       = "production-db-subnet-group"

  subnet_ids = [aws_subnet.private_1.id, aws_subnet.private_2.id]



  tags = {

    Name = "Production DB Subnet Group"

  }

}



# ==========================================

# SECURITY CONFIGURATION

# ==========================================



# Security Group to control network access to the database

resource "aws_security_group" "db_sg" {

  name        = "production-db-sg"

  description = "Allow inbound PostgreSQL traffic"

  vpc_id      = aws_vpc.main.id



  # Inbound Rule: Allow PostgreSQL traffic (Port 5432)

  ingress {

    description = "PostgreSQL from allowed sources"

    from_port   = 5432

    to_port     = 5432

    protocol    = "tcp"

    

    # CRITICAL: For production, do NOT use "0.0.0.0/0". 

    # Instead, reference your application's security group using 'security_groups'

    cidr_blocks = ["10.0.0.0/16"] 

  }



  # Outbound Rule: Allow all traffic out (needed for updates/extensions if required)

  egress {

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }



  tags = {

    Name = "production-db-security-group"

  }

}



# ==========================================

# RDS POSTGRESQL INSTANCE

# ==========================================



resource "aws_db_instance" "postgres" {

  identifier        = "production-postgres-db"

  engine            = "postgres"

  engine_version    = "16.1"          # Specify your desired PostgreSQL version

  instance_class    = "db.t4g.medium" # Burst-capable, modern Graviton instance type



  # Storage Configuration

  allocated_storage     = 20    # Gigabytes

  max_allocated_storage = 100   # Enables Storage Autoscaling for reliability

  storage_type          = "gp3" # General Purpose SSD with predictable performance



  # Credentials (Use a secrets manager in true production environments!)

  db_name  = "production_db"

  username = "db_admin"

  password = "SuperSecretPassword123!" # Change this or inject via variables



  # High Availability & Networking

  db_subnet_group_name   = aws_db_subnet_group.db_subnets.name

  vpc_security_group_ids = [aws_security_group.db_sg.id]

  multi_az               = true  # CRITICAL FOR RELIABILITY: Creates a standby in AZ 2

  publicly_accessible    = false # Keeps the database hidden from the public internet



  # Backups & Maintenance

  backup_retention_period   = 7                       # Keep 7 days of automated backups

  backup_window             = "03:00-04:00"           # Everyday UTC

  maintenance_window        = "Sat:04:15-Sat:05:15"   # Weekly maintenance UTC

  deletion_protection       = true                    # Prevents accidental 'terraform destroy'

  skip_final_snapshot       = false                   # Forces a backup if you ever do destroy it

  final_snapshot_identifier = "production-postgres-db-final-snapshot"



  tags = {

    Environment = "Production"

    ManagedBy   = "Terraform"

  }

}



# ==========================================

# OUTPUTS

# ==========================================



output "db_endpoint" {

  description = "The connection endpoint for the PostgreSQL database"

  value       = aws_db_instance.postgres.endpoint

}



output "db_port" {

  description = "The port the database is listening on"

  value       = aws_db_instance.postgres.port

}