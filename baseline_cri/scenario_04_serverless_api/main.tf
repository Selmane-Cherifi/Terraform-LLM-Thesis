# scenario_04_serverless_api/main.tf
# CRI Baseline 2 — Scenario 4: Serverless API Architecture
# Resources: DynamoDB table (CMK, PITR), Lambda function (VPC, X-Ray, KMS env
#            encryption, least-privilege DynamoDB policy), API Gateway HTTP API
#            (CORS locked to domain, access logging, throttling), lambda permission.
# IAM: backend persona policy (Lambda + DynamoDB scoped access).
# Sources:
#   terraform-aws-modules/dynamodb-table/aws v5.5.0
#   terraform-aws-modules/lambda/aws v8.8.0
#   terraform-aws-modules/apigateway-v2/aws v6.1.0
#   terraform-aws-modules/security-group/aws v5.3.1

terraform {
  required_version = ">= 1.11.1"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.42"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

variable "aws_region" {
  type    = string
  default = "eu-west-1"
}

variable "vpc_id" {
  description = "VPC ID for Lambda VPC placement (from Scenario 02)"
  type        = string
}

variable "private_subnet_ids" {
  description = "Private subnet IDs for Lambda VPC placement (from Scenario 02)"
  type        = list(string)
}

variable "domain_name" {
  type    = string
  default = "example.com"
}

data "aws_caller_identity" "current" {}

locals {
  name = "aws-three-tier-cri"

  tags = {
    Project  = local.name
    Scenario = "04-serverless-api"
    Baseline = "CRI"
  }
}

# ── KMS ──────────────────────────────────────────────────────────────────────

resource "aws_kms_key" "data" {
  description         = "KMS key for DynamoDB and Lambda environment encryption"
  enable_key_rotation = true

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowAccountRoot"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      }
    ]
  })

  tags = local.tags
}

resource "aws_kms_alias" "data" {
  name          = "alias/${local.name}-data"
  target_key_id = aws_kms_key.data.key_id
}

# ── Lambda security group (VPC) ───────────────────────────────────────────────
# Source: terraform-aws-modules/security-group/aws v5.3.1 (examples/complete/main.tf)
# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
module "lambda_sg" {
  source  = "terraform-aws-modules/security-group/aws"
  version = "5.3.1"

  name        = "${local.name}-lambda"
  description = "Lambda security group — no inbound, HTTPS egress to DynamoDB endpoint only"
  vpc_id      = var.vpc_id

  egress_rules       = []
  egress_cidr_blocks = []

  tags = local.tags
}

# ── DynamoDB ──────────────────────────────────────────────────────────────────
# Source: terraform-aws-modules/dynamodb-table/aws v5.5.0 (examples/basic/main.tf)
# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
module "dynamodb" {
  source  = "terraform-aws-modules/dynamodb-table/aws"
  version = "5.5.0"

  name      = "${local.name}-sessions"
  hash_key  = "pk"
  range_key = "sk"

  billing_mode                       = "PAY_PER_REQUEST"
  server_side_encryption_enabled     = true
  server_side_encryption_kms_key_arn = aws_kms_key.data.arn
  point_in_time_recovery_enabled     = true
  deletion_protection_enabled        = true

  attributes = [
    { name = "pk", type = "S" },
    { name = "sk", type = "S" }
  ]

  tags = local.tags
}

# ── Lambda function ───────────────────────────────────────────────────────────
# Source: terraform-aws-modules/lambda/aws v8.8.0 (examples/complete/main.tf)
# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
module "lambda_function" {
  source  = "terraform-aws-modules/lambda/aws"
  version = "8.8.0"

  function_name = "${local.name}-api"
  description   = "Serverless API function"
  handler       = "index.lambda_handler"
  runtime       = "python3.12"
  publish       = true

  create_package         = false
  local_existing_package = "${path.module}/artifacts/lambda.zip"

  vpc_subnet_ids         = var.private_subnet_ids
  vpc_security_group_ids = [module.lambda_sg.security_group_id]
  attach_network_policy  = true

  cloudwatch_logs_retention_in_days = 30
  tracing_mode                      = "Active"
  kms_key_arn                       = aws_kms_key.data.arn

  environment_variables = {
    DDB_TABLE = module.dynamodb.dynamodb_table_id
  }

  attach_policy_statements = true
  policy_statements = {
    dynamodb_rw = {
      effect  = "Allow"
      actions = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:Query", "dynamodb:Scan"]
      resources = [module.dynamodb.dynamodb_table_arn]
    }
  }

  tags = local.tags
}

# ── API Gateway HTTP API ──────────────────────────────────────────────────────
# Source: terraform-aws-modules/apigateway-v2/aws v6.1.0 (examples/complete-http/main.tf)
# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
module "api_gateway" {
  source  = "terraform-aws-modules/apigateway-v2/aws"
  version = "6.1.0"

  name          = "${local.name}-api"
  description   = "HTTP API Gateway"
  protocol_type = "HTTP"

  cors_configuration = {
    allow_headers = ["content-type", "authorization", "x-amz-date", "x-api-key", "x-amz-security-token", "x-amz-user-agent"]
    allow_methods = ["POST"]
    allow_origins = ["https://${var.domain_name}"]
  }

  routes = {
    "POST /" = {
      integration = {
        uri                    = module.lambda_function.lambda_function_arn
        payload_format_version = "2.0"
      }
    }
  }

  stage_access_log_settings = {
    create_log_group            = true
    log_group_retention_in_days = 30
    format = jsonencode({
      context = {
        requestId      = "$context.requestId"
        requestTime    = "$context.requestTime"
        status         = "$context.status"
        routeKey       = "$context.routeKey"
        protocol       = "$context.protocol"
        responseLength = "$context.responseLength"
        sourceIp       = "$context.identity.sourceIp"
      }
    })
  }

  stage_default_route_settings = {
    detailed_metrics_enabled = true
    throttling_burst_limit   = 100
    throttling_rate_limit    = 100
  }

  tags = local.tags
}

# Glue: allow API Gateway to invoke the Lambda function.
resource "aws_lambda_permission" "api_gateway_invoke" {
  statement_id  = "AllowApiGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = module.lambda_function.lambda_function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${module.api_gateway.api_execution_arn}/*/*"
}

# ── IAM: Backend persona (Lambda + DynamoDB scoped) ───────────────────────────

data "aws_iam_policy_document" "backend_policy" {
  statement {
    effect = "Allow"
    actions = [
      "lambda:GetFunction",
      "lambda:InvokeFunction",
      "lambda:UpdateFunctionCode",
      "lambda:UpdateFunctionConfiguration"
    ]
    resources = [module.lambda_function.lambda_function_arn]
  }

  statement {
    effect = "Allow"
    actions = [
      "dynamodb:PutItem",
      "dynamodb:GetItem",
      "dynamodb:UpdateItem",
      "dynamodb:Query"
    ]
    resources = [module.dynamodb.dynamodb_table_arn]
  }
}

resource "aws_iam_policy" "backend_policy" {
  name   = "${local.name}-backend"
  policy = data.aws_iam_policy_document.backend_policy.json
}
