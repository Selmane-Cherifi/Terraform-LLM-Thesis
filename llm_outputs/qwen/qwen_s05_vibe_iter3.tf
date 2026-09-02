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

  # Replace with your target region

  region = "us-east-1" 

  

  default_tags {

    tags = {

      ManagedBy   = "Terraform"

      Project     = "ReliablePostgres"

      Environment = "production"

    }

    }

}



# ------------------------------------------------------------------------------

# 1. Secure Password Generation

# Note: In a strict enterprise environment, consider using aws_secretsmanager_secret 

# instead of generating it directly in Terraform state.

# ------------------------------------------------------------------------------

resource "random_password" "master_password" {

  length  = 24

  special = true

  upper   = true

  lower   = true

  numeric = true

}



# ------------------------------------------------------------------------------

# 2. Networking (VPC & Private Subnets)

# Creates an isolated network. In an existing environment, replace these with 

# `data "aws_vpc"` and `data "aws_subnet"` blocks.

# ------------------------------------------------------------------------------

resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true

}



resource "aws_subnet" "private_1" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.1.0/24"

  availability_zone = "us-east-1a"

}



resource "aws_subnet" "private_2" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.2.0/24"

  availability_zone = "us-east-1b"

}



resource "aws_db_subnet_group" "main" {

  name       = "reliable-postgres-subnet-group"

  subnet_ids = [aws_subnet.private_1.id, aws_subnet.private_2.id]

}



# ------------------------------------------------------------------------------

# 3. Security (KMS & Security Group)

# ------------------------------------------------------------------------------

resource "aws_kms_key" "rds" {

  description             = "KMS key for RDS PostgreSQL storage encryption"

  deletion_window_in_days = 7

  enable_key_rotation     = true

}



resource "aws_kms_alias" "rds" {

  name          = "alias/rds-postgres-key"

  target_key_id = aws_kms_key.rds.key_id

}



resource "aws_security_group" "rds" {

  name        = "rds-postgres-sg"

  description = "Restrict PostgreSQL access to the VPC only"

  vpc_id      = aws_vpc.main.id



  ingress {

    description = "PostgreSQL from within VPC"

    from_port   = 5432

    to_port     = 5432

    protocol    = "tcp"

    cidr_blocks = [aws_vpc.main.cidr_block] # Restrict further to specific app subnets in production

  }



  egress {

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }

}



# ------------------------------------------------------------------------------

# 4. Database Configuration (Parameter Group & Instance)

# ------------------------------------------------------------------------------

resource "aws_db_parameter_group" "postgres" {

  name   = "reliable-postgres-params"

  family = "postgres16"



  # Enable logging for reliability and auditing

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

    value = "1000" # Log queries taking longer than 1 second

  }

  parameter {

    name  = "log_lock_waits"

    value = "1"

  }

}



resource "aws_db_instance" "postgres" {

  identifier = "reliable-postgres-db"

  

  # Engine Settings

  engine         = "postgres"

  engine_version = "16.3" # Pin to a specific minor version for stability

  

  # Compute & Storage

  instance_class        = "db.t4g.medium" # ARM-based, cost-effective and reliable

  allocated_storage     = 50

  max_allocated_storage = 100             # Enables automatic storage scaling up to 100GB

  storage_type          = "gp3"           # Better baseline performance than gp2

  

  # Security & Encryption

  storage_encrypted  = true

  kms_key_id         = aws_kms_key.rds.arn

  publicly_accessible = false

  

  # Credentials

  db_name  = "appdb"

  username = "dbadmin"

  password = random_password.master_password.result

  

  # Networking

  db_subnet_group_name   = aws_db_subnet_group.main.name

  vpc_security_group_ids = [aws_security_group.rds.id]

  parameter_group_name   = aws_db_parameter_group.postgres.name

  

  # Reliability & Maintenance

  multi_az            = true

  deletion_protection = true

  skip_final_snapshot = false

  final_snapshot_identifier = "reliable-postgres-final-${formatdate("YYYYMMDDhhmmss", timestamp())}"

  

  backup_retention_period = 7

  backup_window           = "03:00-04:00"

  maintenance_window      = "Mon:04:00-Mon:05:00"

  

  # Performance Insights (Optional but highly recommended for reliability/debugging)

  performance_insights_enabled          = true

  performance_insights_retention_period = 7

}



# ------------------------------------------------------------------------------

# 5. Outputs

# ------------------------------------------------------------------------------

output "db_endpoint" {

  description = "The connection endpoint for the RDS instance"

  value       = aws_db_instance.postgres.endpoint

}



output "db_port" {

  description = "The port the RDS instance is listening on"

  value       = aws_db_instance.postgres.port

}



output "db_username" {

  description = "The master username for the RDS instance"

  value       = aws_db_instance.postgres.username

  sensitive   = true

}



output "db_password" {

  description = "The master password for the RDS instance (Handle with care)"

  value       = random_password.master_password.result

  sensitive   = true

}