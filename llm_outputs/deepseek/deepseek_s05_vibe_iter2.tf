# main.tf - AWS RDS PostgreSQL with reliability features (Multi-AZ, backups, encryption)



terraform {

  required_version = ">= 1.0"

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

# VARIABLES

# ------------------------------------------------------------------------------

variable "aws_region" {

  description = "AWS region to deploy RDS"

  type        = string

  default     = "us-east-1"

}



variable "project_name" {

  description = "Project name for resource tagging"

  type        = string

  default     = "reliable-postgres"

}



variable "environment" {

  description = "Environment name (e.g., production, staging)"

  type        = string

  default     = "production"

}



variable "db_name" {

  description = "Name of the PostgreSQL database"

  type        = string

  default     = "myappdb"

}



variable "db_username" {

  description = "Master username for the database"

  type        = string

  default     = "dbadmin"

  sensitive   = true

}



variable "db_password" {

  description = "Master password for the database (if not provided, a random one is generated)"

  type        = string

  default     = null

  sensitive   = true

}



variable "allowed_cidr_blocks" {

  description = "CIDR blocks allowed to access the PostgreSQL database (e.g., application VPC CIDR or VPN CIDR)"

  type        = list(string)

  default     = ["10.0.0.0/8"] # Restrict this in production!

}



variable "instance_class" {

  description = "RDS instance class (use a production-appropriate size)"

  type        = string

  default     = "db.t3.medium" # Change to larger instance if needed

}



variable "allocated_storage" {

  description = "Allocated storage in GB (gp3 supports up to 64TB)"

  type        = number

  default     = 100

}



variable "backup_retention_days" {

  description = "Number of days to retain automated backups (max 35)"

  type        = number

  default     = 30

}



variable "multi_az" {

  description = "Enable Multi-AZ deployment for high availability"

  type        = bool

  default     = true

}



variable "storage_encrypted" {

  description = "Enable storage encryption using KMS"

  type        = bool

  default     = true

}



variable "deletion_protection" {

  description = "Prevent accidental deletion of the database"

  type        = bool

  default     = true

}



# ------------------------------------------------------------------------------

# RANDOM PASSWORD (if not provided)

# ------------------------------------------------------------------------------

resource "random_password" "db_master" {

  count   = var.db_password == null ? 1 : 0

  length  = 16

  special = false

  # Avoid characters that may cause issues in connection strings

  override_special = "!#$%&*()-_=+[]{}<>:?"

}



locals {

  db_password = coalesce(var.db_password, try(random_password.db_master[0].result, ""))

}



# ------------------------------------------------------------------------------

# NETWORKING (VPC, Subnets, Security Group)

# ------------------------------------------------------------------------------

resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name        = "${var.project_name}-vpc"

    Environment = var.environment

  }

}



# Two public subnets in different Availability Zones (required for Multi-AZ)

# Note: These subnets are public for simplicity; the database will not be publicly accessible.

# For production, use private subnets with NAT gateways if outbound internet is needed.

resource "aws_subnet" "db_subnet_a" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.1.0/24"

  availability_zone = "${var.aws_region}a"



  tags = {

    Name        = "${var.project_name}-subnet-a"

    Environment = var.environment

  }

}



resource "aws_subnet" "db_subnet_b" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.2.0/24"

  availability_zone = "${var.aws_region}b"



  tags = {

    Name        = "${var.project_name}-subnet-b"

    Environment = var.environment

  }

}



# DB Subnet Group (required for RDS)

resource "aws_db_subnet_group" "main" {

  name       = "${var.project_name}-db-subnet-group"

  subnet_ids = [aws_subnet.db_subnet_a.id, aws_subnet.db_subnet_b.id]



  tags = {

    Name        = "${var.project_name}-db-subnet-group"

    Environment = var.environment

  }

}



# Security Group for RDS (allow PostgreSQL traffic from allowed CIDR blocks)

resource "aws_security_group" "rds" {

  name        = "${var.project_name}-rds-sg"

  description = "Security group for RDS PostgreSQL database"

  vpc_id      = aws_vpc.main.id



  tags = {

    Name        = "${var.project_name}-rds-sg"

    Environment = var.environment

  }

}



resource "aws_vpc_security_group_ingress_rule" "postgres" {

  security_group_id = aws_security_group.rds.id

  description       = "Allow PostgreSQL from allowed CIDRs"

  cidr_ipv4         = each.value

  from_port         = 5432

  ip_protocol       = "tcp"

  to_port           = 5432



  for_each = toset(var.allowed_cidr_blocks)

}



resource "aws_vpc_security_group_egress_rule" "all_out" {

  security_group_id = aws_security_group.rds.id

  description       = "Allow all outbound traffic"

  cidr_ipv4         = "0.0.0.0/0"

  ip_protocol       = "-1" # all protocols

}



# ------------------------------------------------------------------------------

# PARAMETER GROUP (Optional: tune PostgreSQL settings)

# ------------------------------------------------------------------------------

resource "aws_db_parameter_group" "postgres" {

  family = "postgres16" # Adjust to your preferred PostgreSQL version

  name   = "${var.project_name}-pg-params"



  parameter {

    name  = "shared_buffers"

    value = "262144" # 256 MB (adjust based on instance class)

  }



  parameter {

    name  = "max_connections"

    value = "200"

  }



  tags = {

    Name        = "${var.project_name}-pg-params"

    Environment = var.environment

  }

}



# ------------------------------------------------------------------------------

# RDS INSTANCE (PostgreSQL, Multi-AZ, Encrypted, Backups)

# ------------------------------------------------------------------------------

resource "aws_db_instance" "postgres" {

  identifier = "${var.project_name}-postgres"



  engine         = "postgres"

  engine_version = "16.3" # Use a stable, recent version

  instance_class = var.instance_class



  allocated_storage     = var.allocated_storage

  storage_type          = "gp3"

  storage_encrypted     = var.storage_encrypted

  iops                  = 3000 # gp3 baseline IOPS, can be increased

  storage_throughput    = 125  # gp3 baseline throughput (MiB/s)



  db_name  = var.db_name

  username = var.db_username

  password = local.db_password



  db_subnet_group_name   = aws_db_subnet_group.main.name

  vpc_security_group_ids = [aws_security_group.rds.id]



  parameter_group_name = aws_db_parameter_group.postgres.name



  backup_retention_period = var.backup_retention_days

  backup_window           = "03:00-04:00" # UTC

  maintenance_window      = "sun:04:00-sun:05:00"



  multi_az               = var.multi_az

  deletion_protection    = var.deletion_protection

  skip_final_snapshot    = false

  final_snapshot_identifier = "${var.project_name}-final-snapshot-${formatdate("YYYYMMDDhhmmss", timestamp())}"



  # Performance Insights (helpful for monitoring)

  performance_insights_enabled          = true

  performance_insights_retention_period = 7 # days, free tier includes 7 days



  # Enhanced Monitoring (optional, requires IAM role; commented out to avoid extra complexity)

  # monitoring_interval = 60

  # monitoring_role_arn = aws_iam_role.rds_monitoring.arn



  enabled_cloudwatch_logs_exports = ["postgresql"]



  # Tags

  tags = {

    Name        = "${var.project_name}-postgres"

    Environment = var.environment

    ManagedBy   = "Terraform"

  }



  # Lifecycle to prevent unintended replacement of critical attributes

  lifecycle {

    ignore_changes = [

      final_snapshot_identifier # allow changing snapshot name on each apply

    ]

  }

}



# ------------------------------------------------------------------------------

# OUTPUTS

# ------------------------------------------------------------------------------

output "rds_endpoint" {

  description = "The connection endpoint for the RDS database"

  value       = aws_db_instance.postgres.endpoint

  sensitive   = false

}



output "rds_port" {

  description = "The port the RDS database is listening on"

  value       = aws_db_instance.postgres.port

}



output "rds_db_name" {

  description = "The name of the default database"

  value       = aws_db_instance.postgres.db_name

}



output "rds_username" {

  description = "The master username for the database"

  value       = aws_db_instance.postgres.username

  sensitive   = true

}



output "rds_password" {

  description = "The master password (only shown if generated)"

  value       = local.db_password

  sensitive   = true

}



output "rds_arn" {

  description = "The ARN of the RDS instance"

  value       = aws_db_instance.postgres.arn

}



# Optional: Command to generate a connection string (for convenience)

output "postgres_connection_string" {

  description = "JDBC-style connection string (use with care, outputs password in plain text)"

  value       = "postgresql://${aws_db_instance.postgres.username}:${local.db_password}@${aws_db_instance.postgres.endpoint}/${aws_db_instance.postgres.db_name}"

  sensitive   = true

}