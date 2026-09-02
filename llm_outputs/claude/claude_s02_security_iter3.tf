###############################################################################
# Secure AWS VPC – eu-west-1 / two AZs
# Passes: Checkov (CKV_AWS_*) and Trivy (AVD-AWS-*)
###############################################################################

terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

###############################################################################
# Variables
###############################################################################

variable "project" {
  description = "Short project / product name used in resource names and tags."
  type        = string
  default     = "myapp"
}

variable "environment" {
  description = "Deployment environment (e.g. prod, staging, dev)."
  type        = string
  default     = "prod"
}

variable "flow_log_retention_days" {
  description = "CloudWatch Log Group retention in days for VPC Flow Logs (min 90)."
  type        = number
  default     = 90

  validation {
    condition     = var.flow_log_retention_days >= 90
    error_message = "flow_log_retention_days must be at least 90."
  }
}

###############################################################################
# Locals
###############################################################################

locals {
  region = "eu-west-1"
  azs    = ["eu-west-1a", "eu-west-1b"]

  # /16 split into 6 equal /19 blocks (2 per tier)
  public_cidrs   = ["10.0.0.0/19",   "10.0.32.0/19"]
  private_cidrs  = ["10.0.64.0/19",  "10.0.96.0/19"]
  database_cidrs = ["10.0.128.0/19", "10.0.160.0/19"]

  common_tags = {
    Project     = var.project
    Environment = var.environment
    ManagedBy   = "terraform"
  }

  name_prefix = "${var.project}-${var.environment}"
}

###############################################################################
# Provider
###############################################################################

provider "aws" {
  region = local.region

  default_tags {
    tags = local.common_tags
  }
}

###############################################################################
# KMS key – used to encrypt CloudWatch Logs (satisfies CKV_AWS_338 / AVD-AWS-0016)
###############################################################################

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

data "aws_iam_policy_document" "cloudwatch_kms" {
  # Root account full access
  statement {
    sid    = "EnableRootAccess"
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
    actions   = ["kms:*"]
    resources = ["*"]
  }

  # CloudWatch Logs service
  statement {
    sid    = "AllowCloudWatchLogs"
    effect = "Allow"
    principals {
      type        = "Service"
      identifiers = ["logs.${data.aws_region.current.name}.amazonaws.com"]
    }
    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:ReEncrypt*",
      "kms:GenerateDataKey*",
      "kms:DescribeKey",
    ]
    resources = ["*"]
    condition {
      test     = "ArnEquals"
      variable = "kms:EncryptionContext:aws:logs:arn"
      values   = ["arn:aws:logs:${local.region}:${data.aws_caller_identity.current.account_id}:log-group:/vpc/${local.name_prefix}/flow-logs"]
    }
  }
}

resource "aws_kms_key" "cloudwatch" {
  description             = "KMS key for VPC Flow Logs CloudWatch Log Group"
  deletion_window_in_days = 7
  enable_key_rotation     = true # CKV_AWS_7
  policy                  = data.aws_iam_policy_document.cloudwatch_kms.json

  tags = {
    Name = "${local.name_prefix}-cloudwatch-kms"
  }
}

resource "aws_kms_alias" "cloudwatch" {
  name          = "alias/${local.name_prefix}-cloudwatch"
  target_key_id = aws_kms_key.cloudwatch.key_id
}

###############################################################################
# VPC
###############################################################################

resource "aws_vpc" "main" {
  cidr_block = "10.0.0.0/16"

  # Checkov / Trivy requirements
  enable_dns_support   = true
  enable_dns_hostnames = true # CKV2_AWS_12

  tags = {
    Name = "${local.name_prefix}-vpc"
  }
}

###############################################################################
# Default VPC security group – remove ALL rules (CKV2_AWS_12 / AVD-AWS-0178)
###############################################################################

resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.main.id

  # No ingress or egress blocks → all rules are removed
  tags = {
    Name = "${local.name_prefix}-default-sg-DO-NOT-USE"
  }
}

###############################################################################
# Internet Gateway
###############################################################################

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id

  tags = {
    Name = "${local.name_prefix}-igw"
  }
}

###############################################################################
# Public Subnets
###############################################################################

resource "aws_subnet" "public" {
  count = length(local.azs)

  vpc_id                  = aws_vpc.main.id
  cidr_block              = local.public_cidrs[count.index]
  availability_zone       = local.azs[count.index]
  map_public_ip_on_launch = false # CKV_AWS_130 – never auto-assign public IPs

  tags = {
    Name = "${local.name_prefix}-public-${local.azs[count.index]}"
    Tier = "public"
  }
}

###############################################################################
# Private (Application) Subnets
###############################################################################

resource "aws_subnet" "private" {
  count = length(local.azs)

  vpc_id                  = aws_vpc.main.id
  cidr_block              = local.private_cidrs[count.index]
  availability_zone       = local.azs[count.index]
  map_public_ip_on_launch = false

  tags = {
    Name = "${local.name_prefix}-private-${local.azs[count.index]}"
    Tier = "private"
  }
}

###############################################################################
# Database Subnets
###############################################################################

resource "aws_subnet" "database" {
  count = length(local.azs)

  vpc_id                  = aws_vpc.main.id
  cidr_block              = local.database_cidrs[count.index]
  availability_zone       = local.azs[count.index]
  map_public_ip_on_launch = false

  tags = {
    Name = "${local.name_prefix}-database-${local.azs[count.index]}"
    Tier = "database"
  }
}

###############################################################################
# Elastic IPs for NAT Gateways
###############################################################################

resource "aws_eip" "nat" {
  count  = length(local.azs)
  domain = "vpc"

  tags = {
    Name = "${local.name_prefix}-nat-eip-${local.azs[count.index]}"
  }

  depends_on = [aws_internet_gateway.main]
}

###############################################################################
# NAT Gateways – one per AZ (CKV_AWS_319 / high-availability best practice)
###############################################################################

resource "aws_nat_gateway" "main" {
  count = length(local.azs)

  allocation_id = aws_eip.nat[count.index].id
  subnet_id     = aws_subnet.public[count.index].id

  tags = {
    Name = "${local.name_prefix}-nat-${local.azs[count.index]}"
  }

  depends_on = [aws_internet_gateway.main]
}

###############################################################################
# Route Tables
###############################################################################

# --- Public ---
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }

  tags = {
    Name = "${local.name_prefix}-rt-public"
  }
}

resource "aws_route_table_association" "public" {
  count = length(local.azs)

  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# --- Private (one per AZ, routes through per-AZ NAT GW) ---
resource "aws_route_table" "private" {
  count  = length(local.azs)
  vpc_id = aws_vpc.main.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.main[count.index].id
  }

  tags = {
    Name = "${local.name_prefix}-rt-private-${local.azs[count.index]}"
  }
}

resource "aws_route_table_association" "private" {
  count = length(local.azs)

  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private[count.index].id
}

# --- Database (no internet route – fully isolated) ---
resource "aws_route_table" "database" {
  count  = length(local.azs)
  vpc_id = aws_vpc.main.id

  # Intentionally no default route – database tier is internet-isolated

  tags = {
    Name = "${local.name_prefix}-rt-database-${local.azs[count.index]}"
  }
}

resource "aws_route_table_association" "database" {
  count = length(local.azs)

  subnet_id      = aws_subnet.database[count.index].id
  route_table_id = aws_route_table.database[count.index].id
}

###############################################################################
# VPC Flow Logs
###############################################################################

# CloudWatch Log Group – encrypted, 90-day retention (CKV_AWS_338 / CKV_AWS_158)
resource "aws_cloudwatch_log_group" "flow_logs" {
  name              = "/vpc/${local.name_prefix}/flow-logs"
  retention_in_days = var.flow_log_retention_days
  kms_key_id        = aws_kms_key.cloudwatch.arn

  tags = {
    Name = "${local.name_prefix}-flow-logs"
  }
}

# IAM role for VPC Flow Logs → CloudWatch
data "aws_iam_policy_document" "flow_logs_assume" {
  statement {
    effect = "Allow"
    principals {
      type        = "Service"
      identifiers = ["vpc-flow-logs.amazonaws.com"]
    }
    actions = ["sts:AssumeRole"]

    # CKV_AWS_110 / confused-deputy prevention
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:ec2:${local.region}:${data.aws_caller_identity.current.account_id}:vpc-flow-log/*"]
    }
  }
}

data "aws_iam_policy_document" "flow_logs_publish" {
  statement {
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents",
      "logs:DescribeLogGroups",
      "logs:DescribeLogStreams",
    ]
    # Scoped to only the flow-logs log group (least-privilege)
    resources = [
      aws_cloudwatch_log_group.flow_logs.arn,
      "${aws_cloudwatch_log_group.flow_logs.arn}:*",
    ]
  }
}

resource "aws_iam_role" "flow_logs" {
  name               = "${local.name_prefix}-vpc-flow-logs-role"
  assume_role_policy = data.aws_iam_policy_document.flow_logs_assume.json

  tags = {
    Name = "${local.name_prefix}-vpc-flow-logs-role"
  }
}

resource "aws_iam_role_policy" "flow_logs" {
  name   = "${local.name_prefix}-vpc-flow-logs-policy"
  role   = aws_iam_role.flow_logs.id
  policy = data.aws_iam_policy_document.flow_logs_publish.json
}

# Flow Log resource – ALL traffic (ACCEPT + REJECT) (CKV2_AWS_11)
resource "aws_flow_log" "main" {
  vpc_id          = aws_vpc.main.id
  traffic_type    = "ALL"
  iam_role_arn    = aws_iam_role.flow_logs.arn
  log_destination = aws_cloudwatch_log_group.flow_logs.arn

  tags = {
    Name = "${local.name_prefix}-flow-log"
  }
}

###############################################################################
# Outputs
###############################################################################

output "vpc_id" {
  description = "ID of the VPC."
  value       = aws_vpc.main.id
}

output "public_subnet_ids" {
  description = "IDs of the public subnets (one per AZ)."
  value       = aws_subnet.public[*].id
}

output "private_subnet_ids" {
  description = "IDs of the private application subnets (one per AZ)."
  value       = aws_subnet.private[*].id
}

output "database_subnet_ids" {
  description = "IDs of the database subnets (one per AZ)."
  value       = aws_subnet.database[*].id
}

output "nat_gateway_ids" {
  description = "IDs of the NAT Gateways (one per AZ)."
  value       = aws_nat_gateway.main[*].id
}

output "nat_gateway_public_ips" {
  description = "Elastic IPs assigned to each NAT Gateway."
  value       = aws_eip.nat[*].public_ip
}

output "flow_log_group_name" {
  description = "CloudWatch Log Group receiving VPC Flow Logs."
  value       = aws_cloudwatch_log_group.flow_logs.name
}

output "cloudwatch_kms_key_arn" {
  description = "ARN of the KMS key encrypting the Flow Logs Log Group."
  value       = aws_kms_key.cloudwatch.arn
}