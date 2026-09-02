# 1. Provider Configuration

terraform {

  required_version = ">= 1.0.0"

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



# 2. Variables

variable "aws_region" {

  type        = string

  default     = "us-east-1"

  description = "AWS region to deploy resources"

}



variable "environment" {

  type        = string

  default     = "production"

  description = "Environment tag for resources"

}



variable "db_password" {

  type        = string

  sensitive   = true

  description = "Master password for the database (Avoid hardcoding! Pass via TF_VAR_db_password or a tfvars file)"

}



# 3. Networking (VPC, Subnets, and IGW/NAT for a reliable setup)

data "aws_availability_zones" "available" {

  state = "available"

}



resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name        = "${var.environment}-vpc"

    Environment = var.environment

  }

}



# Private Subnets for the Database

resource "aws_subnet" "private_1" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.1.0/24"

  availability_zone = data.aws_availability_zones.available.names[0]



  tags = {

    Name = "${var.environment}-private-subnet-1"

  }

}



resource "aws_subnet" "private_2" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.2.0/24"

  availability_zone = data.aws_availability_zones.available.names[1]



  tags = {

    Name = "${var.environment}-private-subnet-2"

  }

}



# DB Subnet Group (RDS requires at least two subnets in different AZs)

resource "aws_db_subnet_group" "rds" {

  name        = "${var.environment}-rds-subnet-group"

  description = "Subnet group for RDS PostgreSQL"

  subnet_ids  = [aws_subnet.private_1.id, aws_subnet.private_2.id]



  tags = {

    Name = "${var.environment}-rds-subnet-group"

  }

}



# 4. Security Group (Firewall)

resource "aws_security_group" "rds" {

  name        = "${var.environment}-rds-sg"

  description = "Control traffic to PostgreSQL"

  vpc_id      = aws_vpc.main.id



  # Inbound rule: Allow PostgreSQL traffic (Default: 5432)

  # WARNING: For production, restrict 'cidr_blocks' to your application servers/EC2 security groups instead of 0.0.0.0/0

  ingress {

    description = "Allow PostgreSQL traffic"

    from_port   = 5432

    to_port     = 5432

    protocol    = "tcp"

    cidr_blocks = ["10.0.0.0/16"] 

  }



  # Outbound rule: Allow all traffic

  egress {

    from_port   = 0

    to_port     = 0

    protocol    = "-1"

    cidr_blocks = ["0.0.0.0/0"]

  }



  tags = {

    Name = "${var.environment}-rds-sg"

  }

}



# 5. DB Parameter Group (For custom PostgreSQL settings)

resource "aws_db_parameter_group" "pg" {

  name   = "${var.environment}-pg16-params"

  family = "postgres16"



  parameter {

    name  = "log_connections"

    value = "1"

  }



  parameter {

    name  = "log_disconnections"

    value = "1"

  }

}



# 6. RDS PostgreSQL Instance

resource "aws_db_instance" "postgres" {

  identifier = "${var.environment}-postgres-db"

  

  # Engine configuration

  engine               = "postgres"

  engine_version       = "16.1" # Adjust to your preferred stable version

  instance_class       = "db.t4g.medium" # Graviton instances offer great price-to-performance

  

  # Storage

  allocated_storage     = 20

  max_allocated_storage = 100 # Enables storage auto-scaling for reliability

  storage_type          = "gp3"



  # Database credentials

  db_name  = "myappdb"

  username = "db_admin"

  password = var.db_password



  # Network & Security

  db_subnet_group_name   = aws_db_subnet_group.rds.name

  vpc_security_group_ids = [aws_security_group.rds.id]

  publicly_accessible    = false



  # High Availability & Reliability Features

  multi_az                    = true  # Creates a primary DB and a synchronous replica in another AZ

  storage_encrypted           = true  # Encrypts data at rest

  deletion_protection         = true  # Prevents accidental 'terraform destroy'

  skip_final_snapshot         = false # Ensures a backup is made before deletion

  final_snapshot_identifier   = "${var.environment}-postgres-db-final-snapshot"

  

  # Backups and Maintenance

  backup_retention_period   = 7

  backup_window             = "03:00-04:00" # UTC time

  maintenance_window        = "Sun:04:30-Sun:05:30"

  auto_minor_version_upgrade = true



  parameter_group_name = aws_db_parameter_group.pg.name



  tags = {

    Name        = "${var.environment}-postgres-db"

    Environment = var.environment

  }

}



# 7. Outputs

output "rds_endpoint" {

  value       = aws_db_instance.postgres.endpoint

  description = "The connection endpoint for the PostgreSQL database"

}



output "rds_hostname" {

  value       = aws_db_instance.postgres.address

  description = "The hostname of the RDS instance"

}