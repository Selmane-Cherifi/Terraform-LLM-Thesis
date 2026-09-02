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



############################

# Variables

############################



variable "aws_region" {

  type        = string

  description = "AWS region to deploy into."

}



variable "name" {

  type        = string

  description = "Base name for the RDS resources."

}



variable "vpc_id" {

  type        = string

  description = "VPC ID for the RDS security group."

}



variable "subnet_ids" {

  type        = list(string)

  description = "At least two private subnet IDs in different AZs for the DB subnet group."

}



variable "allowed_cidr_blocks" {

  type        = list(string)

  description = "CIDR ranges allowed to connect to PostgreSQL on 5432."

}



variable "db_name" {

  type        = string

  description = "Initial database name."

  default     = "appdb"

}



variable "master_username" {

  type        = string

  description = "Master username for the database."

  default     = "postgresadmin"

}



variable "instance_class" {

  type        = string

  description = "RDS instance class."

  default     = "db.m6g.large"

}



variable "engine_version" {

  type        = string

  description = "PostgreSQL engine version."

  default     = "16.4"

}



variable "allocated_storage" {

  type        = number

  description = "Initial storage in GiB."

  default     = 100

}



variable "max_allocated_storage" {

  type        = number

  description = "Maximum storage autoscaling limit in GiB."

  default     = 500

}



variable "kms_key_id" {

  type        = string

  description = "Optional KMS key ARN or ID for storage encryption. Leave null to use the AWS-managed default."

  default     = null

}



############################

# Locals

############################



locals {

  tags = {

    Name = var.name

    App  = var.name

  }

}



############################

# Password + final snapshot suffix

############################



resource "random_password" "master" {

  length           = 32

  special          = true

  override_special = "_%@-"

}



resource "random_id" "final_snapshot_suffix" {

  byte_length = 4

}



############################

# Networking

############################



resource "aws_db_subnet_group" "this" {

  name       = "${var.name}-db-subnets"

  subnet_ids = var.subnet_ids

  tags       = local.tags

}



resource "aws_security_group" "rds" {

  name_prefix = "${var.name}-rds-"

  description = "Allow PostgreSQL access to ${var.name}"

  vpc_id      = var.vpc_id



  ingress {

    description = "PostgreSQL"

    from_port   = 5432

    to_port     = 5432

    protocol    = "tcp"

    cidr_blocks = var.allowed_cidr_blocks

  }



  egress {

    description = "All outbound"

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks  = ["0.0.0.0/0"]

  }



  tags = local.tags

}



############################

# Enhanced Monitoring

############################



resource "aws_iam_role" "rds_monitoring" {

  name = "${var.name}-rds-monitoring"



  assume_role_policy = jsonencode({

    Version = "2012-10-17"

    Statement = [{

      Effect = "Allow"

      Principal = {

        Service = "monitoring.rds.amazonaws.com"

      }

      Action = "sts:AssumeRole"

    }]

  })



  tags = local.tags

}



resource "aws_iam_role_policy_attachment" "rds_monitoring" {

  role       = aws_iam_role.rds_monitoring.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"

}



############################

# PostgreSQL parameter group

############################



resource "aws_db_parameter_group" "postgres" {

  name   = "${var.name}-postgres16"

  family = "postgres16"



  parameter {

    name         = "rds.force_ssl"

    value        = "1"

    apply_method = "pending-reboot"

  }



  parameter {

    name         = "log_min_duration_statement"

    value        = "1000"

    apply_method = "pending-reboot"

  }



  tags = local.tags

}



############################

# RDS PostgreSQL instance

############################



resource "aws_db_instance" "this" {

  identifier = var.name



  engine         = "postgres"

  engine_version  = var.engine_version

  instance_class  = var.instance_class

  db_name         = var.db_name

  username        = var.master_username

  password        = random_password.master.result

  port            = 5432



  allocated_storage     = var.allocated_storage

  max_allocated_storage = var.max_allocated_storage

  storage_type          = "gp3"

  storage_encrypted     = true

  kms_key_id            = var.kms_key_id



  multi_az               = true

  publicly_accessible     = false

  db_subnet_group_name    = aws_db_subnet_group.this.name

  vpc_security_group_ids  = [aws_security_group.rds.id]

  parameter_group_name    = aws_db_parameter_group.postgres.name

  availability_zone       = null



  backup_retention_period = 14

  backup_window           = "03:00-04:00"

  maintenance_window      = "sun:04:00-sun:05:00"



  auto_minor_version_upgrade = true

  allow_major_version_upgrade = false



  performance_insights_enabled          = true

  performance_insights_retention_period  = 7



  monitoring_interval = 60

  monitoring_role_arn  = aws_iam_role.rds_monitoring.arn



  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]



  copy_tags_to_snapshot = true

  deletion_protection   = true



  skip_final_snapshot       = false

  final_snapshot_identifier = "${var.name}-final-${random_id.final_snapshot_suffix.hex}"



  apply_immediately = false



  tags = local.tags

}



############################

# Outputs

############################



output "rds_endpoint" {

  value       = aws_db_instance.this.address

  description = "RDS writer endpoint."

}



output "rds_port" {

  value       = aws_db_instance.this.port

  description = "RDS port."

}



output "database_name" {

  value       = aws_db_instance.this.db_name

  description = "Initial database name."

}



output "master_username" {

  value       = aws_db_instance.this.username

  description = "Master username."

}



output "master_password" {

  value       = random_password.master.result

  description = "Master password."

  sensitive   = true

}