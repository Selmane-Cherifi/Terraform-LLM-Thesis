# main.tf – Reliable AWS RDS PostgreSQL (Multi-AZ, encrypted, backups enabled)



terraform {

  required_version = ">= 1.3"

  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

    random = {

      source  = "hashicorp/random"

      version = "~> 3.5"

    }

  }

}



provider "aws" {

  region = var.aws_region

}



# ------------------------------------------------------------------------------

# Variables

# ------------------------------------------------------------------------------

variable "aws_region" {

  description = "AWS region"

  type        = string

  default     = "us-east-1"

}



variable "environment" {

  description = "Environment name (e.g., dev, staging, prod)"

  type        = string

  default     = "prod"

}



variable "db_name" {

  description = "Name of the initial database"

  type        = string

  default     = "appdb"

}



variable "db_username" {

  description = "Master username for the database"

  type        = string

  default     = "dbadmin"

  sensitive   = true

}



variable "db_instance_class" {

  description = "RDS instance class"

  type        = string

  default     = "db.t3.medium" # Change to a larger class for production workloads

}



variable "allocated_storage" {

  description = "Allocated storage in GB"

  type        = number

  default     = 100

}



variable "max_allocated_storage" {

  description = "Maximum storage for autoscaling in GB"

  type        = number

  default     = 500

}



variable "engine_version" {

  description = "PostgreSQL engine version"

  type        = string

  default     = "16.2" # Use a recent supported version

}



variable "backup_retention_period" {

  description = "Number of days to retain automated backups"

  type        = number

  default     = 30

}



variable "preferred_backup_window" {

  description = "Daily backup window (UTC)"

  type        = string

  default     = "03:00-04:00"

}



variable "preferred_maintenance_window" {

  description = "Weekly maintenance window (UTC)"

  type        = string

  default     = "sun:05:00-sun:06:00"

}



variable "vpc_id" {

  description = "ID of the VPC where RDS will be deployed"

  type        = string

  # No default – must be provided

}



variable "database_subnet_ids" {

  description = "List of subnet IDs for the DB subnet group (at least two in different AZs)"

  type        = list(string)

  # No default – must be provided

}



variable "allowed_cidr_blocks" {

  description = "List of CIDR blocks allowed to connect to the database"

  type        = list(string)

  default     = ["10.0.0.0/8"] # Example: your VPC CIDR

}



variable "deletion_protection" {

  description = "Enable deletion protection for the RDS instance"

  type        = bool

  default     = true

}



variable "multi_az" {

  description = "Enable Multi-AZ deployment for high availability"

  type        = bool

  default     = true

}



# ------------------------------------------------------------------------------

# Random password for the master user (stored securely in Secrets Manager)

# ------------------------------------------------------------------------------

resource "random_password" "master" {

  length  = 32

  special = true

  override_special = "!#$%&*()-_=+[]{}<>:?"

}



resource "aws_secretsmanager_secret" "rds_master" {

  name        = "rds-postgres-${var.environment}-master"

  description = "Master password for RDS PostgreSQL (${var.environment})"

  tags = {

    Environment = var.environment

  }

}



resource "aws_secretsmanager_secret_version" "rds_master" {

  secret_id     = aws_secretsmanager_secret.rds_master.id

  secret_string = random_password.master.result

}



# ------------------------------------------------------------------------------

# DB subnet group – spans multiple AZs for reliability

# ------------------------------------------------------------------------------

resource "aws_db_subnet_group" "main" {

  name        = "rds-postgres-${var.environment}"

  description = "Subnet group for PostgreSQL RDS (${var.environment})"

  subnet_ids  = var.database_subnet_ids



  tags = {

    Name        = "rds-postgres-${var.environment}"

    Environment = var.environment

  }

}



# ------------------------------------------------------------------------------

# Security group – only allows inbound PostgreSQL from allowed CIDRs

# ------------------------------------------------------------------------------

resource "aws_security_group" "rds" {

  name        = "rds-postgres-${var.environment}"

  description = "Security group for PostgreSQL RDS (${var.environment})"

  vpc_id      = var.vpc_id



  ingress {

    from_port   = 5432

    to_port     = 5432

    protocol    = "tcp"

    cidr_blocks = var.allowed_cidr_blocks

    description = "PostgreSQL access from allowed CIDRs"

  }



  egress {

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

    description = "Allow all outbound traffic (required for RDS updates)"

  }



  tags = {

    Name        = "rds-postgres-${var.environment}-sg"

    Environment = var.environment

  }

}



# ------------------------------------------------------------------------------

# DB parameter group – PostgreSQL tuning (example parameters for reliability)

# ------------------------------------------------------------------------------

resource "aws_db_parameter_group" "postgres" {

  name        = "postgres-${var.environment}-params"

  family      = "postgres16" # Must match engine version family

  description = "Custom parameter group for PostgreSQL ${var.environment}"



  # Recommended settings for reliability and observability

  parameter {

    name  = "log_connections"

    value = "1"

  }



  parameter {

    name  = "log_disconnections"

    value = "1"

  }



  parameter {

    name  = "log_statement"

    value = "ddl" # Logs DDL statements for auditing; change to 'mod' or 'all' as needed

  }



  parameter {

    name  = "shared_preload_libraries"

    value = "pg_stat_statements,auto_explain"

    apply_method = "pending-reboot"

  }



  parameter {

    name  = "auto_explain.log_min_duration"

    value = "1000" # Log queries taking >1s (ms)

    apply_method = "pending-reboot"

  }



  parameter {

    name  = "auto_explain.log_analyze"

    value = "1"

    apply_method = "pending-reboot"

  }



  tags = {

    Environment = var.environment

  }

}



# ------------------------------------------------------------------------------

# RDS PostgreSQL instance – production‑ready configuration

# ------------------------------------------------------------------------------

resource "aws_db_instance" "postgres" {

  identifier = "postgres-${var.environment}"



  engine                = "postgres"

  engine_version        = var.engine_version

  instance_class        = var.db_instance_class

  allocated_storage     = var.allocated_storage

  max_allocated_storage = var.max_allocated_storage

  storage_type          = "gp3"

  storage_encrypted     = true



  db_name  = var.db_name

  username = var.db_username

  password = random_password.master.result

  port     = 5432



  # High availability

  multi_az = var.multi_az



  # Network

  db_subnet_group_name   = aws_db_subnet_group.main.name

  vpc_security_group_ids = [aws_security_group.rds.id]

  publicly_accessible    = false



  # Parameter and option groups

  parameter_group_name = aws_db_parameter_group.postgres.name



  # Backup and maintenance

  backup_retention_period = var.backup_retention_period

  backup_window           = var.preferred_backup_window

  maintenance_window      = var.preferred_maintenance_window

  copy_tags_to_snapshot   = true

  deletion_protection     = var.deletion_protection

  skip_final_snapshot     = false # Always create a final snapshot before deletion

  final_snapshot_identifier = "postgres-${var.environment}-final-${formatdate("YYYYMMDDhhmmss", timestamp())}"



  # Monitoring and Performance Insights

  monitoring_interval = 60

  monitoring_role_arn = aws_iam_role.rds_enhanced_monitoring.arn

  performance_insights_enabled          = true

  performance_insights_retention_period = 7 # Days (7 is free tier; higher incurs cost)



  # Auto minor version upgrade for security patches

  auto_minor_version_upgrade = true



  # Deletion protection (controlled by variable)

  deletion_protection = var.deletion_protection



  tags = {

    Name        = "postgres-${var.environment}"

    Environment = var.environment

  }

}



# ------------------------------------------------------------------------------

# IAM role for Enhanced Monitoring

# ------------------------------------------------------------------------------

resource "aws_iam_role" "rds_enhanced_monitoring" {

  name = "rds-enhanced-monitoring-${var.environment}"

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



resource "aws_iam_role_policy_attachment" "rds_enhanced_monitoring" {

  role       = aws_iam_role.rds_enhanced_monitoring.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"

}



# ------------------------------------------------------------------------------

# Outputs

# ------------------------------------------------------------------------------

output "rds_endpoint" {

  description = "RDS instance endpoint (writer)"

  value       = aws_db_instance.postgres.endpoint

}



output "rds_port" {

  description = "RDS instance port"

  value       = aws_db_instance.postgres.port

}



output "rds_database_name" {

  description = "Initial database name"

  value       = aws_db_instance.postgres.db_name

}



output "rds_master_username" {

  description = "Master username"

  value       = var.db_username

}



output "rds_master_password_secret_arn" {

  description = "ARN of the Secrets Manager secret holding the master password"

  value       = aws_secretsmanager_secret.rds_master.arn

}



output "rds_resource_id" {

  description = "RDS resource ID (for IAM authentication etc.)"

  value       = aws_db_instance.postgres.resource_id

}