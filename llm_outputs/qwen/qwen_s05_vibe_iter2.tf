terraform {

  required_version = ">= 1.5.0"



  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

    random = {

      source  = "hashicorp/random"

      version = "~> 3.6"

    }

  }

}



provider "aws" {

  region = var.aws_region

}



# ==============================================================================

# Variables

# ==============================================================================



variable "aws_region" {

  description = "AWS region to deploy resources"

  type        = string

  default     = "us-east-1"

}



variable "environment" {

  description = "Environment name (e.g., dev, staging, prod)"

  type        = string

  default     = "prod"

}



variable "db_name" {

  description = "Name of the PostgreSQL database"

  type        = string

  default     = "appdb"

}



variable "db_username" {

  description = "Master username for the PostgreSQL database"

  type        = string

  default     = "dbadmin"

}



variable "db_instance_class" {

  description = "RDS instance class. Use db.t3.small or larger for production."

  type        = string

  default     = "db.t3.small"

}



variable "allowed_cidr_blocks" {

  description = "CIDR blocks allowed to connect to the database (e.g., your VPC CIDR or specific IP)"

  type        = list(string)

  default     = ["10.0.0.0/16"]

}



# ==============================================================================

# Data Sources

# ==============================================================================



data "aws_availability_zones" "available" {

  state = "available"

}



# ==============================================================================

# Random Password Generation

# ==============================================================================



resource "random_password" "db_password" {

  length           = 16

  special          = true

  override_special = "!#$%&*()-_=+[]{}<>:?"

  min_upper        = 2

  min_lower        = 2

  min_numeric      = 2

  min_special      = 2

}



# ==============================================================================

# Networking (VPC & Subnets)

# ==============================================================================



resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name        = "${var.environment}-rds-vpc"

    Environment = var.environment

  }

}



# Private Subnet 1

resource "aws_subnet" "private_1" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.1.0/24"

  availability_zone = data.aws_availability_zones.available.names[0]



  tags = {

    Name        = "${var.environment}-rds-private-subnet-1"

    Environment = var.environment

  }

}



# Private Subnet 2 (Required for Multi-AZ)

resource "aws_subnet" "private_2" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.2.0/24"

  availability_zone = data.aws_availability_zones.available.names[1]



  tags = {

    Name        = "${var.environment}-rds-private-subnet-2"

    Environment = var.environment

  }

}



# ==============================================================================

# RDS Subnet Group

# ==============================================================================



resource "aws_db_subnet_group" "main" {

  name       = "${var.environment}-rds-subnet-group"

  subnet_ids = [aws_subnet.private_1.id, aws_subnet.private_2.id]



  tags = {

    Name        = "${var.environment}-rds-subnet-group"

    Environment = var.environment

  }

# ==============================================================================

# Security Group

# ==============================================================================



resource "aws_security_group" "rds" {

  name        = "${var.environment}-rds-sg"

  description = "Security group for PostgreSQL RDS instance"

  vpc_id      = aws_vpc.main.id



  ingress {

    description = "PostgreSQL access from allowed CIDRs"

    from_port   = 5432

    to_port     = 5432

    protocol    = "tcp"

    cidr_blocks = var.allowed_cidr_blocks

  }



  egress {

    description = "Allow all outbound traffic"

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }



  tags = {

    Name        = "${var.environment}-rds-sg"

    Environment = var.environment

  }

}



# ==============================================================================

# KMS Key for Storage Encryption

# ==============================================================================



resource "aws_kms_key" "rds" {

  description             = "KMS key for encrypting ${var.environment} RDS PostgreSQL instance"

  deletion_window_in_days = 7

  enable_key_rotation     = true



  tags = {

    Name        = "${var.environment}-rds-kms-key"

    Environment = var.environment

  }

}



resource "aws_kms_alias" "rds" {

  name          = "alias/${var.environment}-rds-key"

  target_key_id = aws_kms_key.rds.key_id

}



# ==============================================================================

# RDS PostgreSQL Instance

# ==============================================================================



resource "aws_db_instance" "postgres" {

  identifier = "${var.environment}-postgres-db"



  # Engine Configuration

  engine               = "postgres"

  engine_version       = "16" # Use a recent, stable major version

  instance_class       = var.db_instance_class

  allocated_storage    = 20

  max_allocated_storage = 100 # Allows storage to autoscale up to 100 GB

  storage_type         = "gp3"

  storage_encrypted    = true

  kms_key_id           = aws_kms_key.rds.arn



  # Database Configuration

  db_name  = var.db_name

  username = var.db_username

  password = random_password.db_password.result



  # Networking

  db_subnet_group_name   = aws_db_subnet_group.main.name

  vpc_security_group_ids = [aws_security_group.rds.id]

  publicly_accessible    = false



  # Reliability & High Availability

  multi_az               = true

  backup_retention_period = 7

  backup_window          = "03:00-04:00"

  maintenance_window     = "Mon:04:00-Mon:05:00"

  

  # Data Protection (Crucial for reliability)

  skip_final_snapshot    = false

  final_snapshot_identifier = "${var.environment}-postgres-db-final-snapshot-${formatdate("YYYYMMDD-hhmm", timestamp())}"

  deletion_protection    = true



  tags = {

    Name        = "${var.environment}-postgres-db"

    Environment = var.environment

  }



  # Ensure KMS key is created before the DB instance

  depends_on = [aws_kms_key.rds]

}



# ==============================================================================

# Outputs

# ==============================================================================



output "db_endpoint" {

  description = "The connection endpoint for the RDS instance"

  value       = aws_db_instance.postgres.endpoint

}



output "db_name" {

  description = "The name of the database"

  value       = aws_db_instance.postgres.db_name

}



output "db_username" {

  description = "The master username for the database"

  value       = aws_db_instance.postgres.username

}



output "db_password" {

  description = "The master password for the database"

  value       = random_password.db_password.result

  sensitive   = true

}



output "security_group_id" {

  description = "The ID of the RDS security group"

  value       = aws_security_group.rds.id

}