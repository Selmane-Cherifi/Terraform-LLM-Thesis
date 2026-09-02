# =============================================================================
# main.tf — AWS RDS PostgreSQL (Production-Grade)
# Provisions: VPC networking, KMS encryption, security groups, parameter group,
# enhanced monitoring, RDS Multi-AZ instance, and CloudWatch alarms.
# =============================================================================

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
  region = var.aws_region

  default_tags {
    tags = {
      Environment = var.environment
      Project     = var.project_name
      ManagedBy   = "terraform"
    }
  }
}

# =============================================================================
# Variables
# =============================================================================

variable "aws_region" {
  description = "AWS region to deploy into"
  type        = string
  default     = "eu-west-1"
}

variable "project_name" {
  description = "Prefix applied to all resource names"
  type        = string
  default     = "myapp"
}

variable "environment" {
  description = "Deployment environment (e.g. prod, staging)"
  type        = string
  default     = "prod"
}

variable "db_name" {
  description = "Name of the initial database to create"
  type        = string
  default     = "appdb"
}

variable "db_username" {
  description = "Master username for the RDS instance"
  type        = string
  default     = "dbadmin"
  sensitive   = true
}

variable "db_password" {
  description = "Master password (min 16 characters; prefer Secrets Manager rotation in production)"
  type        = string
  sensitive   = true
}

variable "db_instance_class" {
  description = "RDS instance type"
  type        = string
  default     = "db.t3.medium"
}

variable "db_engine_version" {
  description = "PostgreSQL engine version"
  type        = string
  default     = "16.3"
}

variable "db_allocated_storage" {
  description = "Initial storage in GiB"
  type        = number
  default     = 20
}

variable "db_max_allocated_storage" {
  description = "Upper storage ceiling for autoscaling in GiB (0 = disabled)"
  type        = number
  default     = 200
}

variable "backup_retention_days" {
  description = "Number of days to retain automated backups (1–35)"
  type        = number
  default     = 7
}

variable "backup_window" {
  description = "Daily backup window in UTC (hh:mm-hh:mm)"
  type        = string
  default     = "03:00-04:00"
}

variable "maintenance_window" {
  description = "Weekly maintenance window"
  type        = string
  default     = "Mon:04:00-Mon:05:00"
}

variable "alarm_cpu_threshold" {
  description = "CPU % that triggers the high-CPU alarm"
  type        = number
  default     = 80
}

variable "alarm_connections_threshold" {
  description = "Connection count that triggers the high-connections alarm"
  type        = number
  default     = 200
}

variable "alarm_free_storage_bytes" {
  description = "Free storage (bytes) that triggers the low-storage alarm"
  type        = number
  default     = 5368709120 # 5 GiB
}

# =============================================================================
# Data Sources
# =============================================================================

data "aws_availability_zones" "available" {
  state = "available"
}

# =============================================================================
# VPC & Private Subnets
# =============================================================================

resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "${var.project_name}-${var.environment}-vpc"
  }
}

# Three private subnets spread across AZs — required for a Multi-AZ DB subnet group
resource "aws_subnet" "private" {
  count             = 3
  vpc_id            = aws_vpc.main.id
  cidr_block        = cidrsubnet("10.0.0.0/16", 8, count.index + 10)
  availability_zone = data.aws_availability_zones.available.names[count.index]

  # Instances in private subnets do NOT get public IPs
  map_public_ip_on_launch = false

  tags = {
    Name = "${var.project_name}-${var.environment}-private-${count.index + 1}"
  }
}

# =============================================================================
# Security Group
# RDS is only reachable on port 5432 from within the VPC CIDR.
# Scope this further to a specific application security group in production.
# =============================================================================

resource "aws_security_group" "rds" {
  name        = "${var.project_name}-${var.environment}-rds-sg"
  description = "Allow PostgreSQL inbound only from within the VPC"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "PostgreSQL from VPC CIDR only"
    from_port   = 5432
    to_port     = 5432
    protocol    = "tcp"
    cidr_blocks = [aws_vpc.main.cidr_block]
  }

  # Restrict egress to VPC as well if your workload allows it
  egress {
    description = "Allow all outbound (restrict further if possible)"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-${var.environment}-rds-sg"
  }
}

# =============================================================================
# KMS Key — Encryption at Rest
# =============================================================================

resource "aws_kms_key" "rds" {
  description             = "KMS key for ${var.project_name} RDS encryption"
  deletion_window_in_days = 30
  enable_key_rotation     = true # Automatic annual rotation

  tags = {
    Name = "${var.project_name}-${var.environment}-rds-kms"
  }
}

resource "aws_kms_alias" "rds" {
  name          = "alias/${var.project_name}-${var.environment}-rds"
  target_key_id = aws_kms_key.rds.key_id
}

# =============================================================================
# DB Subnet Group
# =============================================================================

resource "aws_db_subnet_group" "main" {
  name        = "${var.project_name}-${var.environment}-db-subnet-group"
  description = "Private subnets across 3 AZs for RDS"
  subnet_ids  = aws_subnet.private[*].id

  tags = {
    Name = "${var.project_name}-${var.environment}-db-subnet-group"
  }
}

# =============================================================================
# Parameter Group
# Enforces SSL, enables connection/DDL logging, and tags slow queries.
# =============================================================================

resource "aws_db_parameter_group" "postgres16" {
  name        = "${var.project_name}-${var.environment}-postgres16"
  family      = "postgres16"
  description = "Hardened parameter group for PostgreSQL 16"

  # Reject non-SSL connections
  parameter {
    name         = "rds.force_ssl"
    value        = "1"
    apply_method = "immediate"
  }

  # Audit: log every new connection and disconnection
  parameter {
    name         = "log_connections"
    value        = "1"
    apply_method = "immediate"
  }

  parameter {
    name         = "log_disconnections"
    value        = "1"
    apply_method = "immediate"
  }

  # Log all DDL statements (CREATE, ALTER, DROP, …)
  parameter {
    name         = "log_statement"
    value        = "ddl"
    apply_method = "immediate"
  }

  # Flag slow queries (ms); adjust to taste
  parameter {
    name         = "log_min_duration_statement"
    value        = "1000"
    apply_method = "immediate"
  }

  tags = {
    Name = "${var.project_name}-${var.environment}-postgres16"
  }
}

# =============================================================================
# IAM Role — Enhanced Monitoring
# =============================================================================

resource "aws_iam_role" "rds_monitoring" {
  name = "${var.project_name}-${var.environment}-rds-monitoring"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "monitoring.rds.amazonaws.com" }
    }]
  })

  tags = {
    Name = "${var.project_name}-${var.environment}-rds-monitoring"
  }
}

resource "aws_iam_role_policy_attachment" "rds_monitoring" {
  role       = aws_iam_role.rds_monitoring.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}

# =============================================================================
# RDS PostgreSQL Instance
# =============================================================================

resource "aws_db_instance" "postgres" {
  # ── Identity ──────────────────────────────────────────────────────────────
  identifier = "${var.project_name}-${var.environment}-postgres"

  # ── Engine ────────────────────────────────────────────────────────────────
  engine               = "postgres"
  engine_version       = var.db_engine_version
  instance_class       = var.db_instance_class

  # ── Storage ───────────────────────────────────────────────────────────────
  storage_type          = "gp3"                          # gp3: better price/perf than gp2
  allocated_storage     = var.db_allocated_storage
  max_allocated_storage = var.db_max_allocated_storage   # >0 enables autoscaling
  storage_encrypted     = true
  kms_key_id            = aws_kms_key.rds.arn

  # ── Credentials ───────────────────────────────────────────────────────────
  db_name  = var.db_name
  username = var.db_username
  password = var.db_password

  # ── Networking ────────────────────────────────────────────────────────────
  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.rds.id]
  publicly_accessible    = false   # Must never be true in production
  port                   = 5432

  # ── High Availability ─────────────────────────────────────────────────────
  multi_az = true   # Synchronous standby replica in a second AZ

  # ── Parameter Group ───────────────────────────────────────────────────────
  parameter_group_name = aws_db_parameter_group.postgres16.name

  # ── Backups ───────────────────────────────────────────────────────────────
  backup_retention_period  = var.backup_retention_days
  backup_window            = var.backup_window
  copy_tags_to_snapshot    = true
  delete_automated_backups = false   # Retain backups even after instance deletion

  # ── Maintenance ───────────────────────────────────────────────────────────
  maintenance_window         = var.maintenance_window
  auto_minor_version_upgrade = true    # Apply minor patches automatically
  apply_immediately          = false   # Stage changes through the maintenance window

  # ── Enhanced Monitoring (OS-level metrics every 60 s) ────────────────────
  monitoring_interval = 60
  monitoring_role_arn = aws_iam_role.rds_monitoring.arn

  # ── Performance Insights ──────────────────────────────────────────────────
  performance_insights_enabled          = true
  performance_insights_kms_key_id       = aws_kms_key.rds.arn
  performance_insights_retention_period = 7   # 7 days is free tier; 731 for long-term

  # ── CloudWatch Log Exports ────────────────────────────────────────────────
  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]

  # ── Protection ────────────────────────────────────────────────────────────
  deletion_protection       = true
  skip_final_snapshot       = false
  final_snapshot_identifier = "${var.project_name}-${var.environment}-postgres-final"

  tags = {
    Name = "${var.project_name}-${var.environment}-postgres"
  }
}

# =============================================================================
# CloudWatch Alarms
# =============================================================================

resource "aws_cloudwatch_metric_alarm" "rds_cpu_high" {
  alarm_name          = "${var.project_name}-${var.environment}-rds-cpu-high"
  alarm_description   = "RDS CPU utilization exceeded ${var.alarm_cpu_threshold}%"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  metric_name         = "CPUUtilization"
  namespace           = "AWS/RDS"
  period              = 300
  statistic           = "Average"
  threshold           = var.alarm_cpu_threshold
  treat_missing_data  = "notBreaching"

  dimensions = {
    DBInstanceIdentifier = aws_db_instance.postgres.identifier
  }
}

resource "aws_cloudwatch_metric_alarm" "rds_storage_low" {
  alarm_name          = "${var.project_name}-${var.environment}-rds-storage-low"
  alarm_description   = "RDS free storage dropped below 5 GiB"
  comparison_operator = "LessThanThreshold"
  evaluation_periods  = 2
  metric_name         = "FreeStorageSpace"
  namespace           = "AWS/RDS"
  period              = 300
  statistic           = "Average"
  threshold           = var.alarm_free_storage_bytes
  treat_missing_data  = "notBreaching"

  dimensions = {
    DBInstanceIdentifier = aws_db_instance.postgres.identifier
  }
}

resource "aws_cloudwatch_metric_alarm" "rds_connections_high" {
  alarm_name          = "${var.project_name}-${var.environment}-rds-connections-high"
  alarm_description   = "RDS connection count exceeded ${var.alarm_connections_threshold}"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  metric_name         = "DatabaseConnections"
  namespace           = "AWS/RDS"
  period              = 300
  statistic           = "Average"
  threshold           = var.alarm_connections_threshold
  treat_missing_data  = "notBreaching"

  dimensions = {
    DBInstanceIdentifier = aws_db_instance.postgres.identifier
  }
}

resource "aws_cloudwatch_metric_alarm" "rds_replica_lag" {
  alarm_name          = "${var.project_name}-${var.environment}-rds-replica-lag"
  alarm_description   = "Multi-AZ replica lag exceeded 30 seconds"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 3
  metric_name         = "ReplicaLag"
  namespace           = "AWS/RDS"
  period              = 60
  statistic           = "Average"
  threshold           = 30
  treat_missing_data  = "notBreaching"

  dimensions = {
    DBInstanceIdentifier = aws_db_instance.postgres.identifier
  }
}

# =============================================================================
# Outputs
# =============================================================================

output "db_instance_id" {
  description = "RDS instance identifier"
  value       = aws_db_instance.postgres.id
}

output "db_endpoint" {
  description = "Writer endpoint (host:port)"
  value       = aws_db_instance.postgres.endpoint
  sensitive   = true
}

output "db_port" {
  description = "Database port"
  value       = aws_db_instance.postgres.port
}

output "db_name" {
  description = "Initial database name"
  value       = aws_db_instance.postgres.db_name
}

output "db_arn" {
  description = "RDS instance ARN"
  value       = aws_db_instance.postgres.arn
}

output "kms_key_arn" {
  description = "KMS key ARN used for storage and Performance Insights encryption"
  value       = aws_kms_key.rds.arn
}

output "security_group_id" {
  description = "RDS security group ID (reference this in your application layer SG rules)"
  value       = aws_security_group.rds.id
}

output "db_subnet_group_name" {
  description = "DB subnet group name"
  value       = aws_db_subnet_group.main.name
}