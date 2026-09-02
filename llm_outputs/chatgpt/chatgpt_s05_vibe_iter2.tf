terraform {

  required_version = ">= 1.6.0"



  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = ">= 5.0"

    }

    random = {

      source  = "hashicorp/random"

      version = ">= 3.5"

    }

  }

}



variable "aws_region" {

  description = "AWS region to deploy into."

  type        = string

  default     = "us-east-1"

}



variable "identifier" {

  description = "RDS instance identifier."

  type        = string

  default     = "app-postgres"

}



variable "db_name" {

  description = "Initial PostgreSQL database name."

  type        = string

  default     = "appdb"

}



variable "master_username" {

  description = "Master username for the database."

  type        = string

  default     = "dbadmin"

}



variable "engine_version" {

  description = "PostgreSQL engine version."

  type        = string

  default     = "16.4"

}



variable "instance_class" {

  description = "RDS instance class."

  type        = string

  default     = "db.t4g.medium"

}



variable "allocated_storage" {

  description = "Initial storage in GiB."

  type        = number

  default     = 20

}



variable "max_allocated_storage" {

  description = "Maximum storage autoscaling limit in GiB."

  type        = number

  default     = 100

}



variable "vpc_id" {

  description = "VPC ID for the database security group."

  type        = string

}



variable "private_subnet_ids" {

  description = "At least two private subnet IDs in different AZs."

  type        = list(string)



  validation {

    condition     = length(var.private_subnet_ids) >= 2

    error_message = "Provide at least two private subnet IDs for a reliable multi-AZ subnet group."

  }

}



variable "allowed_cidr_blocks" {

  description = "CIDR blocks allowed to connect to PostgreSQL on port 5432."

  type        = list(string)



  validation {

    condition     = length(var.allowed_cidr_blocks) >= 1

    error_message = "Provide at least one CIDR block that should be allowed to reach the database."

  }

}



locals {

  common_tags = {

    Project = "postgres-rds"

    Managed = "terraform"

  }

}



provider "aws" {

  region = var.aws_region

}



resource "random_password" "master" {

  length           = 32

  special          = true

  override_special = "!#$%&*()-_=+[]{}<>:?"

}



resource "aws_kms_key" "rds" {

  description             = "KMS key for RDS PostgreSQL encryption"

  deletion_window_in_days = 7

  enable_key_rotation     = true

  tags                    = local.common_tags

}



resource "aws_kms_alias" "rds" {

  name          = "alias/${var.identifier}-rds"

  target_key_id = aws_kms_key.rds.key_id

}



resource "aws_security_group" "rds" {

  name        = "${var.identifier}-sg"

  description = "Allow PostgreSQL access to RDS"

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

    cidr_blocks = ["0.0.0.0/0"]

  }



  revoke_rules_on_delete = true

  tags                   = local.common_tags

}



resource "aws_db_subnet_group" "this" {

  name        = "${var.identifier}-subnets"

  description = "Private subnets for PostgreSQL RDS"

  subnet_ids  = var.private_subnet_ids

  tags        = local.common_tags

}



resource "aws_db_instance" "postgres" {

  identifier = var.identifier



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



  multi_az               = true

  publicly_accessible     = false

  db_subnet_group_name    = aws_db_subnet_group.this.name

  vpc_security_group_ids  = [aws_security_group.rds.id]

  storage_encrypted       = true

  kms_key_id              = aws_kms_key.rds.arn

  deletion_protection     = true

  copy_tags_to_snapshot   = true

  apply_immediately      = false

  auto_minor_version_upgrade = true

  allow_major_version_upgrade = false



  backup_retention_period = 14

  backup_window           = "03:00-04:00"

  maintenance_window      = "sun:04:00-sun:05:00"



  enabled_cloudwatch_logs_exports = ["postgresql"]

  performance_insights_enabled    = true

  performance_insights_retention_period = 7



  skip_final_snapshot     = false

  final_snapshot_identifier = "${var.identifier}-final"



  monitoring_interval = 0



  tags = local.common_tags



  lifecycle {

    prevent_destroy = true

  }

}



output "db_endpoint" {

  description = "Hostname of the PostgreSQL instance."

  value       = aws_db_instance.postgres.address

}



output "db_port" {

  description = "Database port."

  value       = aws_db_instance.postgres.port

}



output "db_name" {

  description = "Initial database name."

  value       = aws_db_instance.postgres.db_name

}



output "security_group_id" {

  description = "Security group attached to the database."

  value       = aws_security_group.rds.id

}



output "kms_key_arn" {

  description = "KMS key used for storage encryption."

  value       = aws_kms_key.rds.arn

}