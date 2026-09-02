# ==============================================================================

# Terraform & Provider Configuration

# ==============================================================================

terraform {

  required_version = ">= 1.5.0"



  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

  }

}



provider "aws" {

  # Specify your region here, or set via AWS_DEFAULT_REGION environment variable

  region = var.aws_region

}



# ==============================================================================

# Variables

# ==============================================================================

variable "aws_region" {

  description = "AWS region to deploy resources"

  type        = string

  default     = "us-east- to be supplied via tfvars or environment variables in production"

  type        = string

  sensitive   = true

}



variable "db_instance_class" {

  description = "RDS instance class. Use db.t3.small or larger for production reliability."

  type        = string

  default     = "db.t3.small"

}



variable "db_allocated_storage" {

  description = "Allocated storage in gigabytes"

  type        = number

  default     = 20

}



variable "deletion_protection" {

  description = "Set to true to enable deletion protection. Must be set to false to run 'terraform destroy'."

  type        = bool

  default     = true

}



variable "environment" {

  description = "Environment name (e.g., dev, staging, prod)"

  type        = string

  default     = "prod"

}



# ==============================================================================

# Data Sources

# ==============================================================================

data "aws_availability_zones" "available" {

  state = "available"

}



# ==============================================================================

# Networking (VPC & Subnets)

# Note: In a real-world scenario, you would likely use `data` sources to reference 

# an existing VPC and private subnets rather than creating them here.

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



resource "aws_subnet" "private" {

  count             = 2

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.${10 + count.index}.0/24"

  availability_zone = data.aws_availability_zones.available.names[count.index]



  tags = {

    Name        = "${var.environment}-rds-private-subnet-${count.index + 1}"

    Environment = var.environment

  }

}



# ==============================================================================

# Security

# ==============================================================================

resource "aws_security_group" "rds" {

  name        = "${var.environment}-rds-sg"

  description = "Security group for PostgreSQL RDS instance"

  vpc_id      = aws_vpc.main.id



  # Allow inbound PostgreSQL traffic from within the VPC (restrict to specific app SG in production)

  ingress {

    description = "PostgreSQL from VPC"

    from_port   = 5432

    to_port     = 5432

    protocol    = "tcp"

    cidr_blocks = [aws_vpc.main.cidr_block]

  }



  # Allow all outbound traffic (required for RDS to reach AWS services for backups/monitoring)

  egress {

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

# RDS Configuration

# ==============================================================================

resource "aws_db_subnet_group" "main" {

  name       = "${var.environment}-rds-subnet-group"

  subnet_ids = aws_subnet.private[*].id



  tags = {

    Name        = "${var.environment}-rds-subnet-group"

    Environment = var.environment

  }

}



resource "aws_db_parameter_group" "postgres" {

  name   = "${var.environment}-postgres-params"

  family = "postgres16" # Update to match your chosen engine_version



  # Reliable defaults for logging and connection management

  parameter {

    name  = "log_connections"

    value = "1"

  }

  parameter {

    name  = "log_disconnections"

    value = "1"

 ”

  parameter {

    name  = "log_min_duration_statement"

    value = "1000" # Log queries taking longer than 1 second

  }

  parameter {

    name  = "idle_in_transaction_session_timeout"

    value = "300000" # 5 minutes, prevents connection leaks from holding locks

  }



  tags = {

    Name        = "${var.environment}-postgres-params"

    Environment = var.environment

  }

}



resource "aws_db_instance" "postgres" {

  identifier = "${var.environment}-postgres-db"



  # Engine Configuration

  engine               = "postgres"

  engine_version       = "16" # Use a stable, supported version

  instance_class       = var.db_instance_class

  allocated_storage    = var.db_allocated_storage

  max_allocated_storage = 100 # Allows storage to autoscale up to 100 GB if needed



  # Credentials

  username = var.db_username

  password = var.db_password



  # Networking

  db_subnet_group_name   = aws_db_subnet_group.main.name

  vpc_security_group_ids = [aws_security_group.rds.id]

  port                   = 5432



  # Reliability & High Availability

  multi_az               = true

  storage_encrypted      = true

  deletion_protection    = var.deletion_protection

  skip_final_snapshot    = false

  final_snapshot_identifier = "${var.environment}-postgres-final-snapshot-${formatdate("YYYYMMDD-hhmm", timestamp())}"



  # Backups & Maintenance

  backup_retention_period = 7

  backup_window           = "03:00-04:00"

  maintenance_window      = "Mon:04:00-Mon:05:00"

  

  # Performance & Monitoring

  auto_minor_version_upgrade = true

  monitoring_interval        = 60 # Enhanced monitoring (requires IAM role, omitted here for brevity, but recommended)

  

  # Parameter Group

  parameter_group_name = aws_db_parameter_group.postgres.name



  tags = {

    Name        = "${var.environment}-postgres-db"

    Environment = var.environment

  }

}



# ==============================================================================

# Outputs

# ==============================================================================

output "rds_endpoint" {

  description = "The connection endpoint for the RDS instance"

  value       = aws_db_instance.postgres.endpoint

}



output "rds_port" {

  description = "The port the RDS instance is listening on"

  value       = aws_db_instance.postgres.port

}



output "rds_database_name" {

  description = "The name of the database"

  value       = aws_db_instance.postgres.db_name

}