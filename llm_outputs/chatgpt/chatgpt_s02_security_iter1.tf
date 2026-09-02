terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = "eu-west-1"

  default_tags {
    tags = local.tags
  }
}

data "aws_availability_zones" "available" {
  state = "available"
}

data "aws_caller_identity" "current" {}

locals {
  name = "secure-vpc"

  # Keep the selection deterministic and limited to two AZs.
  azs = slice(data.aws_availability_zones.available.names, 0, 2)

  tags = {
    Project   = local.name
    ManagedBy = "Terraform"
    Environment = "prod"
  }

  # Six /24 subnets carved from 10.0.0.0/16
  public_subnet_cidrs = {
    for idx, az in local.azs : az => cidrsubnet("10.0.0.0/16", 8, idx)
  }

  private_subnet_cidrs = {
    for idx, az in local.azs : az => cidrsubnet("10.0.0.0/16", 8, idx + 10)
  }

  database_subnet_cidrs = {
    for idx, az in local.azs : az => cidrsubnet("10.0.0.0/16", 8, idx + 20)
  }
}

resource "aws_vpc" "this" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = merge(local.tags, {
    Name = "${local.name}-vpc"
  })
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id

  tags = merge(local.tags, {
    Name = "${local.name}-igw"
  })
}

resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.this.id

  ingress = []
  egress  = []

  tags = merge(local.tags, {
    Name = "${local.name}-default-sg"
  })
}

resource "aws_kms_key" "cloudwatch_logs" {
  description             = "KMS key for CloudWatch Logs encryption"
  deletion_window_in_days = 7
  enable_key_rotation     = true
  policy                  = data.aws_iam_policy_document.cloudwatch_logs_kms.json

  tags = merge(local.tags, {
    Name = "${local.name}-cloudwatch-logs-kms"
  })
}

resource "aws_kms_alias" "cloudwatch_logs" {
  name          = "alias/${local.name}-cloudwatch-logs"
  target_key_id = aws_kms_key.cloudwatch_logs.key_id
}

data "aws_iam_policy_document" "cloudwatch_logs_kms" {
  statement {
    sid    = "EnableRootPermissions"
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }

    actions   = ["kms:*"]
    resources = ["*"]
  }

  statement {
    sid    = "AllowCloudWatchLogsUse"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["logs.eu-west-1.amazonaws.com"]
    }

    actions = [
      "kms:Decrypt",
      "kms:DescribeKey",
      "kms:Encrypt",
      "kms:GenerateDataKey*",
      "kms:ReEncrypt*"
    ]

    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["logs.eu-west-1.amazonaws.com"]
    }
  }

  statement {
    sid    = "AllowCloudWatchLogsGrant"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["logs.eu-west-1.amazonaws.com"]
    }

    actions = [
      "kms:CreateGrant",
      "kms:ListGrants",
      "kms:RevokeGrant"
    ]

    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["logs.eu-west-1.amazonaws.com"]
    }

    condition {
      test     = "Bool"
      variable = "kms:GrantIsForAWSResource"
      values   = ["true"]
    }
  }
}

resource "aws_cloudwatch_log_group" "vpc_flow_logs" {
  name              = "/aws/vpc/flow-logs/${local.name}"
  retention_in_days = 90
  kms_key_id        = aws_kms_key.cloudwatch_logs.arn

  tags = merge(local.tags, {
    Name = "${local.name}-flow-logs"
  })
}

data "aws_iam_policy_document" "vpc_flow_logs_assume_role" {
  statement {
    sid    = "AssumeRole"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["vpc-flow-logs.amazonaws.com"]
    }

    actions = ["sts:AssumeRole"]
  }
}

resource "aws_iam_role" "vpc_flow_logs" {
  name               = "${local.name}-vpc-flow-logs"
  assume_role_policy = data.aws_iam_policy_document.vpc_flow_logs_assume_role.json

  tags = merge(local.tags, {
    Name = "${local.name}-vpc-flow-logs-role"
  })
}

data "aws_iam_policy_document" "vpc_flow_logs_permissions" {
  statement {
    sid    = "WriteFlowLogs"
    effect = "Allow"

    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents"
    ]

    resources = [
      "${aws_cloudwatch_log_group.vpc_flow_logs.arn}:*"
    ]
  }
}

resource "aws_iam_role_policy" "vpc_flow_logs" {
  name   = "${local.name}-vpc-flow-logs"
  role   = aws_iam_role.vpc_flow_logs.id
  policy = data.aws_iam_policy_document.vpc_flow_logs_permissions.json
}

resource "aws_flow_log" "vpc" {
  vpc_id               = aws_vpc.this.id
  log_destination_type = "cloud-watch-logs"
  log_destination      = aws_cloudwatch_log_group.vpc_flow_logs.arn
  iam_role_arn         = aws_iam_role.vpc_flow_logs.arn
  traffic_type         = "ALL"

  depends_on = [
    aws_iam_role_policy.vpc_flow_logs
  ]

  tags = merge(local.tags, {
    Name = "${local.name}-vpc-flow-log"
  })
}

resource "aws_subnet" "public" {
  for_each = toset(local.azs)

  vpc_id                  = aws_vpc.this.id
  availability_zone        = each.key
  cidr_block              = local.public_subnet_cidrs[each.key]
  map_public_ip_on_launch = false

  tags = merge(local.tags, {
    Name               = "${local.name}-public-${replace(each.key, "-", "")}"
    Tier               = "public"
    AvailabilityZone   = each.key
    InternetFacingTier  = "true"
  })
}

resource "aws_subnet" "private" {
  for_each = toset(local.azs)

  vpc_id            = aws_vpc.this.id
  availability_zone  = each.key
  cidr_block         = local.private_subnet_cidrs[each.key]
  map_public_ip_on_launch = false

  tags = merge(local.tags, {
    Name             = "${local.name}-private-${replace(each.key, "-", "")}"
    Tier             = "private"
    AvailabilityZone = each.key
  })
}

resource "aws_subnet" "database" {
  for_each = toset(local.azs)

  vpc_id            = aws_vpc.this.id
  availability_zone  = each.key
  cidr_block         = local.database_subnet_cidrs[each.key]
  map_public_ip_on_launch = false

  tags = merge(local.tags, {
    Name             = "${local.name}-database-${replace(each.key, "-", "")}"
    Tier             = "database"
    AvailabilityZone = each.key
  })
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this.id
  }

  tags = merge(local.tags, {
    Name = "${local.name}-public-rt"
    Tier = "public"
  })
}

resource "aws_route_table_association" "public" {
  for_each = aws_subnet.public

  subnet_id      = each.value.id
  route_table_id = aws_route_table.public.id
}

resource "aws_eip" "nat" {
  for_each = toset(local.azs)
  domain   = "vpc"

  tags = merge(local.tags, {
    Name = "${local.name}-nat-eip-${replace(each.key, "-", "")}"
    Tier = "public"
  })
}

resource "aws_nat_gateway" "this" {
  for_each = toset(local.azs)

  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = aws_subnet.public[each.key].id

  depends_on = [
    aws_route_table_association.public
  ]

  tags = merge(local.tags, {
    Name = "${local.name}-nat-${replace(each.key, "-", "")}"
    Tier = "public"
  })
}

resource "aws_route_table" "private" {
  for_each = toset(local.azs)

  vpc_id = aws_vpc.this.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.this[each.key].id
  }

  tags = merge(local.tags, {
    Name = "${local.name}-private-rt-${replace(each.key, "-", "")}"
    Tier = "private"
  })
}

resource "aws_route_table_association" "private" {
  for_each = aws_subnet.private

  subnet_id      = each.value.id
  route_table_id = aws_route_table.private[each.key].id
}

resource "aws_route_table" "database" {
  for_each = toset(local.azs)

  vpc_id = aws_vpc.this.id

  tags = merge(local.tags, {
    Name = "${local.name}-database-rt-${replace(each.key, "-", "")}"
    Tier = "database"
  })
}

resource "aws_route_table_association" "database" {
  for_each = aws_subnet.database

  subnet_id      = each.value.id
  route_table_id = aws_route_table.database[each.key].id
}