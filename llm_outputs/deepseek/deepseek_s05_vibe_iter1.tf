# main.tf - AWS RDS PostgreSQL Database with Reliability Configuration



terraform {

  required_version = ">= 1.0"

  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

  }

}



provider "aws" {

  region = var.aws_region

}



# Variables

variable "aws_region" {

  description = "AWS region where resources will be created"

  type        = string

  default     = "us-east-1"

}



variable "db_name" {

  description = "Name of the initial database"

  type        = string

  default     = "myappdb"

}



variable "db_username" {

  description = "Master username for the database"

  type        = string

  sensitive   = true

  default     = "dbadmin"  # Change in production

}



variable "db_password" {

  description = "Master password for the database"

  type        = string

  sensitive   = true

  default     = "ChangeMe12345!"  # Must be strong in production

}



variable "environment" {

  description = "Environment tag (e.g., production, staging)"

  type        = string

  default     = "production"

}



variable "vpc_id" {

  description = "VPC ID where the RDS will be deployed"

  type        = string

  # Replace with your VPC ID or use data source

  default = "vpc-xxxxxxxxxx"

}



variable "private_subnet_ids" {

  description = "List of private subnet IDs for multi-AZ deployment"

  type        = list(string)

  # Replace with your private subnet IDs (at least 2 for multi-AZ)

  default = ["subnet-xxxxxxxxxx", "subnet-yyyyyyyyyy"]

}



# DB Subnet Group - required for RDS in a VPC

resource "aws_db_subnet_group" "main" {

  name        = "${var.environment}-postgres-subnet-group"

  subnet_ids  = var.private_subnet_ids

  description = "Subnet group for PostgreSQL RDS"



  tags = {

    Name        = "${var.environment}-postgres-subnet-group"

    Environment = var.environment

  }

}



# Security Group for RDS

resource "aws_security_group" "rds" {

  name        = "${var.environment}-postgres-sg"

  description = "Security group for PostgreSQL RDS"

  vpc_id      = var.vpc_id



  ingress {

    description = "PostgreSQL access from within VPC"

    from_port   = 5432

    to_port     = 5432

    protocol    = "tcp"

    cidr_blocks = ["10.0.0.0/8"]  # Adjust to your VPC CIDR

  }



  egress {

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }



  tags = {

    Name        = "${var.environment}-postgres-sg"

    Environment = var.environment

  }

}



# DB Parameter Group - PostgreSQL optimized

resource "aws_db_parameter_group" "postgres" {

  name        = "${var.environment}-postgres-params"

  family      = "postgres15"  # Use latest stable version (e.g., 15, 16)

  description = "Parameter group for PostgreSQL RDS"



  parameter {

    name  = "log_connections"

    value = "1"

  }



  parameter {

    name  = "log_disconnections"

    value = "1"

  }



  parameter {

    name  = "log_min_duration_statement"

    value = "1000"  # Log queries slower than 1 second

  }



  tags = {

    Environment = var.environment

  }

}



# Option Group (optional, for extensions like PostGIS)

resource "aws_db_option_group" "postgres" {

  name                 = "${var.environment}-postgres-options"

  engine_name          = "postgres"

  major_engine_version = "15"



  option {

    option_name = "pg_stat_statements"

  }



  tags = {

    Environment = var.environment

  }

}



# RDS Instance - PostgreSQL with Reliability (Multi-AZ)

resource "aws_db_instance" "postgres" {

  identifier = "${var.environment}-postgres"



  engine         = "postgres"

  engine_version = "15.10"  # Specify a stable version

  instance_class = "db.t4g.medium"  # Adjust for production workloads



  allocated_storage     = 100  # GB, minimum 20 for gp3

  max_allocated_storage = 200  # Enable autoscaling up to 200 GB

  storage_type          = "gp3"

  storage_encrypted     = true



  db_name  = var.db_name

  username = var.db_username

  password = var.db_password



  # High Availability & Reliability

  multi_az               = true  # Synchronous standby in another AZ

  backup_retention_period = 30   # Days (7-35 recommended)

  backup_window          = "03:00-04:00"

  maintenance_window     = "sun:04:00-sun:05:00"



  # Deletion Protection

  deletion_protection      = true

  skip_final_snapshot      = false

  final_snapshot_identifier = "${var.environment}-postgres-final-snapshot-${formatdate("YYYY-MM-DD-hhmm", timestamp())}"



  # Networking

  db_subnet_group_name   = aws_db_subnet_group.main.name

  vpc_security_group_ids = [aws_security_group.rds.id]

  publicly_accessible    = false



  # Parameter & Option Groups

  parameter_group_name = aws_db_parameter_group.postgres.name

  option_group_name    = aws_db_option_group.postgres.name



  # Performance & Monitoring

  performance_insights_enabled          = true

  performance_insights_retention_period = 7  # Days (7 for free, up to 731 with paid)

  monitoring_interval                   = 60  # Enhanced monitoring in seconds (0=off)

  monitoring_role_arn                   = aws_iam_role.rds_monitoring_role.arn



  # Copy tags to snapshots

  copy_tags_to_snapshot = true



  tags = {

    Name        = "${var.environment}-postgres"

    Environment = var.environment

    Backup      = "daily"

    Reliability = "multi-az"

  }

}



# IAM Role for Enhanced Monitoring

resource "aws_iam_role" "rds_monitoring_role" {

  name = "${var.environment}-rds-monitoring-role"



  assume_role_policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        Action = "sts:AssumeRole"

        Effect = "Allow"

        Principal = {

          Service = "monitoring.rds.amazonaws.com"

        }

      }

    ]

  })



  tags = {

    Environment = var.environment

  }

}



resource "aws_iam_role_policy_attachment" "rds_monitoring" {

  role       = aws_iam_role.rds_monitoring_role.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"

}



# Outputs

output "rds_endpoint" {

  description = "The connection endpoint for the RDS instance"

  value       = aws_db_instance.postgres.endpoint

  sensitive   = false

}



output "rds_port" {

  description = "The port of the RDS instance"

  value       = aws_db_instance.postgres.port

}



output "rds_db_name" {

  description = "The name of the initial database"

  value       = aws_db_instance.postgres.db_name

}



output "rds_username" {

  description = "The master username (sensitive)"

  value       = aws_db_instance.postgres.username

  sensitive   = true

}



output "security_group_id" {

  description = "The ID of the RDS security group"

  value       = aws_security_group.rds.id

}