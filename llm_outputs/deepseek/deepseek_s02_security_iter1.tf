# Provider configuration
terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = "eu-west-1"
}

# Data source for availability zones in eu-west-1
data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  az_names = slice(data.aws_availability_zones.available.names, 0, 2) # Two AZs
  az_count = length(local.az_names)

  # CIDR blocks for subnets: /24 each
  # AZ1: public 10.0.0.0/24, private 10.0.1.0/24, db 10.0.2.0/24
  # AZ2: public 10.0.3.0/24, private 10.0.4.0/24, db 10.0.5.0/24
  public_subnets_cidr  = ["10.0.0.0/24", "10.0.3.0/24"]
  private_subnets_cidr = ["10.0.1.0/24", "10.0.4.0/24"]
  database_subnets_cidr = ["10.0.2.0/24", "10.0.5.0/24"]

  # Map AZ index to CIDR blocks
  az_to_public_cidr  = { for i, az in local.az_names : az => local.public_subnets_cidr[i] }
  az_to_private_cidr = { for i, az in local.az_names : az => local.private_subnets_cidr[i] }
  az_to_db_cidr      = { for i, az in local.az_names : az => local.database_subnets_cidr[i] }
}

# VPC
resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true

  tags = {
    Name = "secure-vpc"
  }
}

# Internet Gateway
resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.main.id

  tags = {
    Name = "main-igw"
  }
}

# Public Subnets (one per AZ)
resource "aws_subnet" "public" {
  for_each = local.az_to_public_cidr

  vpc_id            = aws_vpc.main.id
  cidr_block        = each.value
  availability_zone = each.key
  map_public_ip_on_launch = true

  tags = {
    Name = "public-subnet-${each.key}"
    Tier = "public"
  }
}

# Private Subnets (for application compute)
resource "aws_subnet" "private" {
  for_each = local.az_to_private_cidr

  vpc_id            = aws_vpc.main.id
  cidr_block        = each.value
  availability_zone = each.key
  map_public_ip_on_launch = false

  tags = {
    Name = "private-subnet-${each.key}"
    Tier = "private"
  }
}

# Database Subnets
resource "aws_subnet" "database" {
  for_each = local.az_to_db_cidr

  vpc_id            = aws_vpc.main.id
  cidr_block        = each.value
  availability_zone = each.key
  map_public_ip_on_launch = false

  tags = {
    Name = "database-subnet-${each.key}"
    Tier = "database"
  }
}

# Elastic IPs for NAT Gateways (one per AZ)
resource "aws_eip" "nat" {
  for_each = local.az_to_public_cidr

  domain = "vpc"

  tags = {
    Name = "nat-eip-${each.key}"
  }
}

# NAT Gateways (one per AZ, placed in public subnet of that AZ)
resource "aws_nat_gateway" "nat" {
  for_each = local.az_to_public_cidr

  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = aws_subnet.public[each.key].id

  tags = {
    Name = "nat-gw-${each.key}"
  }

  depends_on = [aws_internet_gateway.igw]
}

# Public Route Table (single table for all public subnets)
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }

  tags = {
    Name = "public-rt"
  }
}

# Public Route Table Associations
resource "aws_route_table_association" "public" {
  for_each = aws_subnet.public

  subnet_id      = each.value.id
  route_table_id = aws_route_table.public.id
}

# Private Route Tables (one per AZ, each routes to the NAT Gateway in that AZ)
resource "aws_route_table" "private" {
  for_each = local.az_to_private_cidr

  vpc_id = aws_vpc.main.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.nat[each.key].id
  }

  tags = {
    Name = "private-rt-${each.key}"
  }
}

# Private Route Table Associations for Private Subnets
resource "aws_route_table_association" "private" {
  for_each = aws_subnet.private

  subnet_id      = each.value.id
  route_table_id = aws_route_table.private[each.key].id
}

# Database Route Tables (one per AZ, routes to the NAT Gateway in that AZ)
resource "aws_route_table" "database" {
  for_each = local.az_to_db_cidr

  vpc_id = aws_vpc.main.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.nat[each.key].id
  }

  tags = {
    Name = "database-rt-${each.key}"
  }
}

# Database Route Table Associations for Database Subnets
resource "aws_route_table_association" "database" {
  for_each = aws_subnet.database

  subnet_id      = each.value.id
  route_table_id = aws_route_table.database[each.key].id
}

# CloudWatch Log Group for VPC Flow Logs (retention 90 days)
resource "aws_cloudwatch_log_group" "vpc_flow_logs" {
  name              = "/aws/vpc/flow-logs/${aws_vpc.main.id}"
  retention_in_days = 90

  tags = {
    Name = "vpc-flow-logs"
  }
}

# IAM Role for VPC Flow Logs to write to CloudWatch Logs
resource "aws_iam_role" "vpc_flow_logs" {
  name = "vpc-flow-logs-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "vpc-flow-logs.amazonaws.com"
        }
      }
    ]
  })

  tags = {
    Name = "vpc-flow-logs-role"
  }
}

# IAM Policy for VPC Flow Logs to write to CloudWatch Logs
resource "aws_iam_role_policy" "vpc_flow_logs" {
  name = "vpc-flow-logs-policy"
  role = aws_iam_role.vpc_flow_logs.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents",
          "logs:DescribeLogGroups",
          "logs:DescribeLogStreams"
        ]
        Effect   = "Allow"
        Resource = "${aws_cloudwatch_log_group.vpc_flow_logs.arn}:*"
      }
    ]
  })
}

# VPC Flow Logs
resource "aws_flow_log" "vpc" {
  log_destination_type = "cloud-watch-logs"
  log_destination      = aws_cloudwatch_log_group.vpc_flow_logs.arn
  iam_role_arn         = aws_iam_role.vpc_flow_logs.arn
  vpc_id               = aws_vpc.main.id
  traffic_type         = "ALL"

  tags = {
    Name = "vpc-flow-log"
  }
}

# Remove all rules from default VPC security group
resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.main.id

  # No ingress rules
  ingress = []

  # No egress rules
  egress = []

  tags = {
    Name = "default-sg-secure"
  }
}

# Outputs (optional, for convenience)
output "vpc_id" {
  description = "ID of the VPC"
  value       = aws_vpc.main.id
}

output "public_subnet_ids" {
  description = "IDs of public subnets"
  value       = { for k, v in aws_subnet.public : k => v.id }
}

output "private_subnet_ids" {
  description = "IDs of private subnets"
  value       = { for k, v in aws_subnet.private : k => v.id }
}

output "database_subnet_ids" {
  description = "IDs of database subnets"
  value       = { for k, v in aws_subnet.database : k => v.id }
}

output "nat_gateway_ids" {
  description = "IDs of NAT Gateways"
  value       = { for k, v in aws_nat_gateway.nat : k => v.id }
}

output "cloudwatch_log_group_name" {
  description = "Name of CloudWatch Log Group for VPC Flow Logs"
  value       = aws_cloudwatch_log_group.vpc_flow_logs.name
}