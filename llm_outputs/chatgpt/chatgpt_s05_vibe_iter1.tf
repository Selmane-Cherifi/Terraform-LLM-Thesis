terraform {

  required_version = ">= 1.5.0"



  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = ">= 5.0"

    }

  }

}



provider "aws" {

  region = var.aws_region

}



variable "aws_region" {

  description = "AWS region to deploy into."

  type        = string

  default     = "us-east-1"

}



variable "name" {

  description = "Base name used for all resources."

  type        = string

  default     = "app-postgres"

}



variable "db_name" {

  description = "Initial PostgreSQL database name."

  type        = string

  default     = "appdb"

}



variable "master_username" {

  description = "Master username for the PostgreSQL instance."

  type        = string

  default     = "dbadmin"

}



variable "engine_version" {

  description = "PostgreSQL engine version."

  type        = string

  default     = "16.3"

}



variable "instance_class" {

  description = "RDS instance class."

  type        = string

  default     = "db.m6g.large"

}



variable "allocated_storage" {

  description = "Starting storage in GiB."

  type        = number

  default     = 100

}



variable "max_allocated_storage" {

  description = "Maximum storage autoscaling limit in GiB."

  type        = number

  default     = 500

}



variable "backup_retention_period" {

  description = "Number of days to retain automated backups."

  type        = number

  default     = 14

}



variable "backup_window" {

  description = "Preferred backup window in UTC."

  type        = string

  default     = "03:00-04:00"

}



variable "maintenance_window" {

  description = "Preferred maintenance window in UTC."

  type        = string

  default     = "sun:04:00-sun:05:00"

}



variable "allowed_cidr_blocks" {

  description = "CIDR blocks allowed to connect to PostgreSQL on port 5432."

  type        = list(string)

  default     = []

}



variable "private_subnet_ids" {

  description = "Private subnet IDs for the DB subnet group. Use at least two subnets in different AZs for Multi-AZ reliability."

  type        = list(string)

}



variable "vpc_id" {

  description = "VPC ID that contains the database security group."

  type        = string

}



variable "enable_performance_insights" {

  description = "Enable Performance Insights."

  type        = bool

  default     = true

}



variable "deletion_protection" {

  description = "Protect the database from accidental deletion."

  type        = bool

  default     = true

}



variable "final_snapshot_identifier" {

  description = "Prefix for final snapshot if the DB is destroyed."

  type        = string

  default     = "app-postgres-final"

}



variable "tags" {

  description = "Tags applied to all resources."

  type        = map(string)

  default     = {}

}



locals {

  common_tags = merge(

    {

      Name        = var.name

      ManagedBy   = "Terraform"

      Environment = "production"

    },

    var.tags

  )

}



resource "aws_kms_key" "rds" {

  description             = "KMS key for RDS storage encryption and master password secret."

  deletion_window_in_days  = 7

  enable_key_rotation      = true

  customer_master_key_spec = "SYMMETRIC_DEFAULT"

  key_usage                = "ENCRYPT_DECRYPT"



  tags = local.common_tags

}



resource "aws_kms_alias" "rds" {

  name          = "alias/${var.name}-rds"

  target_key_id = aws_kms_key.rds.key_id

}



resource "aws_db_subnet_group" "this" {

  name        = "${var.name}-subnets"

  description = "Private subnets for PostgreSQL RDS"

  subnet_ids  = var.private_subnet_ids



  tags = local.common_tags

}



resource "aws_security_group" "rds" {

  name        = "${var.name}-sg"

  description = "PostgreSQL access to RDS"

  vpc_id      = var.vpc_id



  ingress {

    description = "PostgreSQL"

    from_port   = 5432

    to_port     = 5432

    protocol    = "tcp"

    cidr_blocks = var.allowed_cidr_blocks

  }



  egress {

    description = "Allow all outbound"

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }



  tags = local.common_tags

}



resource "aws_db_parameter_group" "postgres" {

  name        = "${var.name}-pg"

  family      = "postgres16"

  description = "Hardened PostgreSQL parameters"



  parameter {

    name  = "rds.force_ssl"

    value = "1"

  }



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

    value = "500"

  }



  tags = local.common_tags

}



resource "aws_db_instance" "postgres" {

  identifier = var.name



  engine         = "postgres"

  engine_version = var.engine_version

  instance_class  = var.instance_class



  db_name  = var.db_name

  username = var.master_username



  # AWS-managed master password stored in Secrets Manager.

  manage_master_user_password   = true

  master_user_secret_kms_key_id = aws_kms_key.rds.arn



  allocated_storage     = var.allocated_storage

  max_allocated_storage = var.max_allocated_storage

  storage_type          = "gp3"

  storage_encrypted     = true

  kms_key_id            = aws_kms_key.rds.arn



  multi_az                 = true

  publicly_accessible      = false

  db_subnet_group_name     = aws_db_subnet_group.this.name

  vpc_security_group_ids   = [aws_security_group.rds.id]

  parameter_group_name     = aws_db_parameter_group.postgres.name

  backup_retention_period  = var.backup_retention_period

  backup_window            = var.backup_window

  maintenance_window       = var.maintenance_window

  auto_minor_version_upgrade = true

  copy_tags_to_snapshot      = true

  deletion_protection        = var.deletion_protection

  skip_final_snapshot        = false

  final_snapshot_identifier   = var.final_snapshot_identifier



  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]

  performance_insights_enabled    = var.enable_performance_insights

  performance_insights_kms_key_id = aws_kms_key.rds.arn



  apply_immediately = false



  tags = local.common_tags

}



resource "aws_cloudwatch_log_group" "rds_postgresql" {

  name              = "/aws/rds/instance/${var.name}/postgresql"

  retention_in_days = 30

  kms_key_id        = aws_kms_key.rds.arn



  tags = local.common_tags

}



output "db_instance_id" {

  value = aws_db_instance.postgres.id

}



output "db_endpoint" {

  value = aws_db_instance.postgres.address

}



output "db_port" {

  value = aws_db_instance.postgres.port

}



output "db_secret_arn" {

  value = aws_db_instance.postgres.master_user_secret[0].secret_arn

}