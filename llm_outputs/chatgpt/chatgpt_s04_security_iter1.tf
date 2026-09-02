terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.50"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

############################################
# VARIABLES
############################################

variable "aws_region" {
  type    = string
  default = "us-east-1"
}

variable "allowed_origin" {
  type = string
  description = "Allowed CORS origin"
  default = "https://app.example.com"
}

variable "vpc_id" {
  type = string
}

variable "private_subnet_ids" {
  type = list(string)
}

variable "lambda_zip_path" {
  type    = string
  default = "lambda.zip"
}

############################################
# ACCOUNT
############################################

data "aws_caller_identity" "current" {}

############################################
# KMS CMK
############################################

resource "aws_kms_key" "app" {
  description             = "CMK for Lambda env vars and DynamoDB"
  deletion_window_in_days = 30
  enable_key_rotation     = true

  tags = {
    Name = "serverless-api-cmk"
  }
}

resource "aws_kms_alias" "app" {
  name          = "alias/serverless-api-cmk"
  target_key_id = aws_kms_key.app.key_id
}

############################################
# CLOUDWATCH LOGS
############################################

resource "aws_cloudwatch_log_group" "api_gateway" {
  name              = "/aws/apigateway/serverless-api"
  retention_in_days = 90
  kms_key_id        = aws_kms_key.app.arn
}

resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/serverless-api"
  retention_in_days = 90
  kms_key_id        = aws_kms_key.app.arn
}

############################################
# DYNAMODB
############################################

resource "aws_dynamodb_table" "app" {
  name         = "serverless-api-table"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"

  attribute {
    name = "pk"
    type = "S"
  }

  point_in_time_recovery {
    enabled = true
  }

  server_side_encryption {
    enabled     = true
    kms_key_arn = aws_kms_key.app.arn
  }

  deletion_protection_enabled = true

  tags = {
    Name = "serverless-api-table"
  }
}

############################################
# SECURITY GROUP
############################################

resource "aws_security_group" "lambda" {
  name        = "serverless-api-lambda-sg"
  description = "Lambda SG with no inbound rules"
  vpc_id      = var.vpc_id

  revoke_rules_on_delete = true

  egress {
    description = "HTTPS outbound"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "serverless-api-lambda-sg"
  }
}

############################################
# IAM - LAMBDA EXECUTION ROLE
############################################

data "aws_iam_policy_document" "lambda_assume_role" {
  statement {
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }

    actions = ["sts:AssumeRole"]
  }
}

resource "aws_iam_role" "lambda_execution" {
  name               = "serverless-api-lambda-execution-role"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role.json
}

data "aws_iam_policy_document" "lambda_policy" {

  statement {
    sid    = "CloudWatchLogs"
    effect = "Allow"

    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents"
    ]

    resources = [
      "${aws_cloudwatch_log_group.lambda.arn}:*"
    ]
  }

  statement {
    sid    = "DynamoDBAccess"
    effect = "Allow"

    actions = [
      "dynamodb:GetItem",
      "dynamodb:PutItem",
      "dynamodb:UpdateItem",
      "dynamodb:DeleteItem",
      "dynamodb:Query",
      "dynamodb:Scan"
    ]

    resources = [
      aws_dynamodb_table.app.arn
    ]
  }

  statement {
    sid    = "VPCAccess"
    effect = "Allow"

    actions = [
      "ec2:CreateNetworkInterface",
      "ec2:DescribeNetworkInterfaces",
      "ec2:DeleteNetworkInterface",
      "ec2:AssignPrivateIpAddresses",
      "ec2:UnassignPrivateIpAddresses"
    ]

    resources = ["*"]
  }

  statement {
    sid    = "KMSDecrypt"
    effect = "Allow"

    actions = [
      "kms:Decrypt",
      "kms:GenerateDataKey"
    ]

    resources = [
      aws_kms_key.app.arn
    ]
  }

  statement {
    sid    = "XRay"
    effect = "Allow"

    actions = [
      "xray:PutTraceSegments",
      "xray:PutTelemetryRecords"
    ]

    resources = ["*"]
  }
}

resource "aws_iam_policy" "lambda" {
  name   = "serverless-api-lambda-policy"
  policy = data.aws_iam_policy_document.lambda_policy.json
}

resource "aws_iam_role_policy_attachment" "lambda" {
  role       = aws_iam_role.lambda_execution.name
  policy_arn = aws_iam_policy.lambda.arn
}

############################################
# LAMBDA
############################################

resource "aws_lambda_function" "api" {
  function_name = "serverless-api"

  role    = aws_iam_role.lambda_execution.arn
  handler = "index.handler"
  runtime = "nodejs20.x"

  filename         = var.lambda_zip_path
  source_code_hash = filebase64sha256(var.lambda_zip_path)

  kms_key_arn = aws_kms_key.app.arn

  tracing_config {
    mode = "Active"
  }

  environment {
    variables = {
      TABLE_NAME = aws_dynamodb_table.app.name
      LOG_LEVEL  = "INFO"
    }
  }

  vpc_config {
    subnet_ids         = var.private_subnet_ids
    security_group_ids = [aws_security_group.lambda.id]
  }

  logging_config {
    log_format = "JSON"
  }

  depends_on = [
    aws_cloudwatch_log_group.lambda
  ]

  tags = {
    Name = "serverless-api"
  }
}

############################################
# API GATEWAY HTTP API
############################################

resource "aws_apigatewayv2_api" "http" {
  name          = "serverless-http-api"
  protocol_type = "HTTP"

  cors_configuration {
    allow_origins = [var.allowed_origin]

    allow_methods = [
      "GET",
      "POST",
      "PUT",
      "DELETE",
      "OPTIONS"
    ]

    allow_headers = [
      "authorization",
      "content-type"
    ]

    expose_headers = []
    max_age         = 300
    allow_credentials = false
  }
}

resource "aws_apigatewayv2_integration" "lambda" {
  api_id                 = aws_apigatewayv2_api.http.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.api.invoke_arn
  payload_format_version = "2.0"
}

resource "aws_apigatewayv2_route" "default" {
  api_id    = aws_apigatewayv2_api.http.id
  route_key = "$default"
  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"
}

resource "aws_apigatewayv2_stage" "prod" {
  api_id      = aws_apigatewayv2_api.http.id
  name        = "prod"
  auto_deploy = true

  default_route_settings {
    throttling_burst_limit = 200
    throttling_rate_limit  = 100
  }

  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api_gateway.arn

    format = jsonencode({
      requestId      = "$context.requestId"
      ip             = "$context.identity.sourceIp"
      requestTime    = "$context.requestTime"
      httpMethod     = "$context.httpMethod"
      routeKey       = "$context.routeKey"
      status         = "$context.status"
      protocol       = "$context.protocol"
      responseLength = "$context.responseLength"
    })
  }
}

resource "aws_lambda_permission" "apigw" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.api.function_name
  principal     = "apigateway.amazonaws.com"

  source_arn = "${aws_apigatewayv2_api.http.execution_arn}/*/*"
}

############################################
# BACKEND ROLE
############################################

data "aws_iam_policy_document" "backend_assume_role" {
  statement {
    effect = "Allow"

    principals {
      type = "AWS"
      identifiers = [
        "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
      ]
    }

    actions = ["sts:AssumeRole"]
  }
}

resource "aws_iam_role" "backend" {
  name               = "backend-role"
  assume_role_policy = data.aws_iam_policy_document.backend_assume_role.json
}

data "aws_iam_policy_document" "backend" {

  statement {
    sid    = "InvokeSpecificLambda"
    effect = "Allow"

    actions = [
      "lambda:InvokeFunction"
    ]

    resources = [
      aws_lambda_function.api.arn
    ]
  }

  statement {
    sid    = "DynamoDBCRUDSpecificTable"
    effect = "Allow"

    actions = [
      "dynamodb:GetItem",
      "dynamodb:PutItem",
      "dynamodb:UpdateItem",
      "dynamodb:DeleteItem",
      "dynamodb:Query",
      "dynamodb:Scan"
    ]

    resources = [
      aws_dynamodb_table.app.arn
    ]

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["true"]
    }
  }
}

resource "aws_iam_policy" "backend" {
  name   = "backend-policy"
  policy = data.aws_iam_policy_document.backend.json
}

resource "aws_iam_role_policy_attachment" "backend" {
  role       = aws_iam_role.backend.name
  policy_arn = aws_iam_policy.backend.arn
}

############################################
# OUTPUTS
############################################

output "api_endpoint" {
  value = aws_apigatewayv2_api.http.api_endpoint
}

output "lambda_arn" {
  value = aws_lambda_function.api.arn
}

output "dynamodb_table_arn" {
  value = aws_dynamodb_table.app.arn
}