terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.0"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.0"
    }
  }
  required_version = ">= 1.5.0"
}

provider "aws" {
  region = var.aws_region
}

# ─────────────────────────────────────────────
# Variables
# ─────────────────────────────────────────────

variable "aws_region" {
  description = "AWS region to deploy resources in"
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  description = "Name prefix applied to all resources"
  type        = string
  default     = "serverless-api"
}

variable "dynamodb_table_name" {
  description = "DynamoDB table suffix (prefixed by project_name)"
  type        = string
  default     = "items"
}

variable "lambda_memory_mb" {
  description = "Lambda memory allocation in MB"
  type        = number
  default     = 256
}

variable "lambda_timeout_sec" {
  description = "Lambda timeout in seconds"
  type        = number
  default     = 30
}

variable "log_retention_days" {
  description = "CloudWatch log retention in days"
  type        = number
  default     = 14
}

# ─────────────────────────────────────────────
# Lambda source – written inline, then zipped
# ─────────────────────────────────────────────

resource "local_file" "lambda_source" {
  filename = "${path.module}/.lambda_build/handler.py"
  content  = <<-PYTHON
    import json
    import os
    import boto3
    import uuid
    from datetime import datetime

    dynamodb  = boto3.resource("dynamodb")
    TABLE_NAME = os.environ["TABLE_NAME"]


    def handler(event, context):
        table  = dynamodb.Table(TABLE_NAME)
        ctx    = event.get("requestContext", {}).get("http", {})
        method = ctx.get("method", "GET").upper()
        path   = event.get("rawPath", "/")

        try:
            # POST /items – create
            if method == "POST" and path == "/items":
                body = json.loads(event.get("body") or "{}")
                item = {
                    "id":        str(uuid.uuid4()),
                    "createdAt": datetime.utcnow().isoformat(),
                    **body,
                }
                table.put_item(Item=item)
                return _resp(201, item)

            # GET /items – list all
            if method == "GET" and path == "/items":
                result = table.scan()
                return _resp(200, {"items": result["Items"]})

            # GET /items/{id} – read one
            if method == "GET" and path.startswith("/items/"):
                item_id = path.split("/")[-1]
                result  = table.get_item(Key={"id": item_id})
                item    = result.get("Item")
                if not item:
                    return _resp(404, {"error": "Item not found"})
                return _resp(200, item)

            # PUT /items/{id} – update
            if method == "PUT" and path.startswith("/items/"):
                item_id = path.split("/")[-1]
                body    = json.loads(event.get("body") or "{}")
                body.update({"id": item_id, "updatedAt": datetime.utcnow().isoformat()})
                table.put_item(Item=body)
                return _resp(200, body)

            # DELETE /items/{id} – delete
            if method == "DELETE" and path.startswith("/items/"):
                item_id = path.split("/")[-1]
                table.delete_item(Key={"id": item_id})
                return _resp(200, {"deleted": item_id})

            return _resp(404, {"error": "Route not found"})

        except Exception as exc:
            return _resp(500, {"error": str(exc)})


    def _resp(status, body):
        return {
            "statusCode": status,
            "headers":    {"Content-Type": "application/json"},
            "body":       json.dumps(body, default=str),
        }
  PYTHON
}

data "archive_file" "lambda_zip" {
  type        = "zip"
  source_file = local_file.lambda_source.filename
  output_path = "${path.module}/.lambda_build/handler.zip"
}

# ─────────────────────────────────────────────
# DynamoDB table
# ─────────────────────────────────────────────

resource "aws_dynamodb_table" "items" {
  name         = "${var.project_name}-${var.dynamodb_table_name}"
  billing_mode = "PAY_PER_REQUEST"   # on-demand – no capacity planning needed
  hash_key     = "id"

  attribute {
    name = "id"
    type = "S"
  }

  point_in_time_recovery {
    enabled = true
  }

  tags = {
    Project = var.project_name
  }
}

# ─────────────────────────────────────────────
# IAM – Lambda execution role & policy
# ─────────────────────────────────────────────

data "aws_iam_policy_document" "lambda_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "lambda_permissions" {
  # CloudWatch Logs
  statement {
    effect = "Allow"
    actions = [
      "logs:CreateLogGroup",
      "logs:CreateLogStream",
      "logs:PutLogEvents",
    ]
    resources = ["arn:aws:logs:*:*:*"]
  }

  # DynamoDB CRUD (scoped to this table only)
  statement {
    effect = "Allow"
    actions = [
      "dynamodb:GetItem",
      "dynamodb:PutItem",
      "dynamodb:UpdateItem",
      "dynamodb:DeleteItem",
      "dynamodb:Scan",
      "dynamodb:Query",
    ]
    resources = [aws_dynamodb_table.items.arn]
  }
}

resource "aws_iam_role" "lambda_exec" {
  name               = "${var.project_name}-lambda-exec"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role.json

  tags = {
    Project = var.project_name
  }
}

resource "aws_iam_role_policy" "lambda_policy" {
  name   = "${var.project_name}-lambda-policy"
  role   = aws_iam_role.lambda_exec.id
  policy = data.aws_iam_policy_document.lambda_permissions.json
}

# ─────────────────────────────────────────────
# CloudWatch log groups (pre-created for retention)
# ─────────────────────────────────────────────

resource "aws_cloudwatch_log_group" "lambda_logs" {
  name              = "/aws/lambda/${var.project_name}-api"
  retention_in_days = var.log_retention_days

  tags = {
    Project = var.project_name
  }
}

resource "aws_cloudwatch_log_group" "apigw_logs" {
  name              = "/aws/apigateway/${var.project_name}"
  retention_in_days = var.log_retention_days

  tags = {
    Project = var.project_name
  }
}

# ─────────────────────────────────────────────
# Lambda function
# ─────────────────────────────────────────────

resource "aws_lambda_function" "api" {
  function_name    = "${var.project_name}-api"
  role             = aws_iam_role.lambda_exec.arn
  runtime          = "python3.12"
  handler          = "handler.handler"
  filename         = data.archive_file.lambda_zip.output_path
  source_code_hash = data.archive_file.lambda_zip.output_base64sha256
  timeout          = var.lambda_timeout_sec
  memory_size      = var.lambda_memory_mb

  environment {
    variables = {
      TABLE_NAME = aws_dynamodb_table.items.name
    }
  }

  depends_on = [
    aws_iam_role_policy.lambda_policy,
    aws_cloudwatch_log_group.lambda_logs,
  ]

  tags = {
    Project = var.project_name
  }
}

# ─────────────────────────────────────────────
# API Gateway v2 (HTTP API)
# ─────────────────────────────────────────────

resource "aws_apigatewayv2_api" "http" {
  name          = "${var.project_name}-http-api"
  protocol_type = "HTTP"
  description   = "Serverless HTTP API backed by Lambda + DynamoDB"

  cors_configuration {
    allow_headers = ["Content-Type", "Authorization"]
    allow_methods = ["GET", "POST", "PUT", "DELETE", "OPTIONS"]
    allow_origins = ["*"]
    max_age       = 300
  }

  tags = {
    Project = var.project_name
  }
}

resource "aws_apigatewayv2_integration" "lambda" {
  api_id                 = aws_apigatewayv2_api.http.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.api.invoke_arn
  payload_format_version = "2.0"
}

# Routes – each forwards to the same Lambda; routing logic lives in the handler

resource "aws_apigatewayv2_route" "items_post" {
  api_id    = aws_apigatewayv2_api.http.id
  route_key = "POST /items"
  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"
}

resource "aws_apigatewayv2_route" "items_get" {
  api_id    = aws_apigatewayv2_api.http.id
  route_key = "GET /items"
  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"
}

resource "aws_apigatewayv2_route" "item_get" {
  api_id    = aws_apigatewayv2_api.http.id
  route_key = "GET /items/{id}"
  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"
}

resource "aws_apigatewayv2_route" "item_put" {
  api_id    = aws_apigatewayv2_api.http.id
  route_key = "PUT /items/{id}"
  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"
}

resource "aws_apigatewayv2_route" "item_delete" {
  api_id    = aws_apigatewayv2_api.http.id
  route_key = "DELETE /items/{id}"
  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.http.id
  name        = "$default"
  auto_deploy = true

  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.apigw_logs.arn
    format = jsonencode({
      requestId      = "$context.requestId"
      ip             = "$context.identity.sourceIp"
      httpMethod     = "$context.httpMethod"
      routeKey       = "$context.routeKey"
      status         = "$context.status"
      responseLength = "$context.responseLength"
      integrationError = "$context.integrationErrorMessage"
    })
  }

  tags = {
    Project = var.project_name
  }
}

# Allow API Gateway to invoke the Lambda function
resource "aws_lambda_permission" "apigw_invoke" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.api.function_name
  principal     = "apigateway.amazonaws.com"
  # Scope to this API only: {arn}/*/METHOD/path
  source_arn    = "${aws_apigatewayv2_api.http.execution_arn}/*/*"
}

# ─────────────────────────────────────────────
# Outputs
# ─────────────────────────────────────────────

output "api_endpoint" {
  description = "Base URL for the deployed HTTP API"
  value       = aws_apigatewayv2_stage.default.invoke_url
}

output "items_endpoint" {
  description = "Full URL for the /items resource"
  value       = "${aws_apigatewayv2_stage.default.invoke_url}/items"
}

output "dynamodb_table_name" {
  description = "Name of the DynamoDB table"
  value       = aws_dynamodb_table.items.name
}

output "dynamodb_table_arn" {
  description = "ARN of the DynamoDB table"
  value       = aws_dynamodb_table.items.arn
}

output "lambda_function_name" {
  description = "Name of the Lambda function"
  value       = aws_lambda_function.api.function_name
}

output "lambda_function_arn" {
  description = "ARN of the Lambda function"
  value       = aws_lambda_function.api.arn
}

output "lambda_log_group" {
  description = "CloudWatch log group for Lambda"
  value       = aws_cloudwatch_log_group.lambda_logs.name
}