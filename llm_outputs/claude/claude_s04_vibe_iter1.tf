###############################################################################
# Terraform – Serverless API: API Gateway → Lambda → DynamoDB
# Single-file configuration (main.tf)
###############################################################################

terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.0"
    }
  }
}

###############################################################################
# Variables
###############################################################################

variable "aws_region" {
  description = "AWS region to deploy resources into"
  type        = string
  default     = "eu-west-1"
}

variable "app_name" {
  description = "Application name used as a prefix for all resource names"
  type        = string
  default     = "serverless-api"
}

variable "environment" {
  description = "Deployment environment (dev / staging / prod)"
  type        = string
  default     = "dev"
}

variable "lambda_memory_mb" {
  description = "Memory allocated to the Lambda function in MB"
  type        = number
  default     = 256
}

variable "lambda_timeout_seconds" {
  description = "Lambda function timeout in seconds"
  type        = number
  default     = 30
}

###############################################################################
# Locals
###############################################################################

locals {
  name_prefix = "${var.app_name}-${var.environment}"

  common_tags = {
    Project     = var.app_name
    Environment = var.environment
    ManagedBy   = "Terraform"
  }
}

###############################################################################
# Provider
###############################################################################

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = local.common_tags
  }
}

###############################################################################
# DynamoDB Table
###############################################################################

resource "aws_dynamodb_table" "items" {
  name         = "${local.name_prefix}-items"
  billing_mode = "PAY_PER_REQUEST" # on-demand – no capacity planning needed
  hash_key     = "id"

  attribute {
    name = "id"
    type = "S"
  }

  point_in_time_recovery {
    enabled = true
  }

  server_side_encryption {
    enabled = true # AES-256 encryption at rest
  }

  tags = {
    Name = "${local.name_prefix}-items"
  }
}

###############################################################################
# IAM – Lambda Execution Role
###############################################################################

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

resource "aws_iam_role" "lambda_exec" {
  name               = "${local.name_prefix}-lambda-exec"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role.json
}

# CloudWatch Logs – basic Lambda logging
resource "aws_iam_role_policy_attachment" "lambda_basic_execution" {
  role       = aws_iam_role.lambda_exec.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

# DynamoDB – least-privilege read/write on the items table only
data "aws_iam_policy_document" "dynamodb_access" {
  statement {
    effect = "Allow"
    actions = [
      "dynamodb:GetItem",
      "dynamodb:PutItem",
      "dynamodb:UpdateItem",
      "dynamodb:DeleteItem",
      "dynamodb:Query",
      "dynamodb:Scan",
    ]
    resources = [aws_dynamodb_table.items.arn]
  }
}

resource "aws_iam_policy" "dynamodb_access" {
  name   = "${local.name_prefix}-dynamodb-access"
  policy = data.aws_iam_policy_document.dynamodb_access.json
}

resource "aws_iam_role_policy_attachment" "dynamodb_access" {
  role       = aws_iam_role.lambda_exec.name
  policy_arn = aws_iam_policy.dynamodb_access.arn
}

###############################################################################
# Lambda – inline function code (Python 3.12)
# In production, replace this with an S3 or ECR deployment.
###############################################################################

# Write the handler to a temp directory so we can zip it
resource "local_file" "lambda_handler" {
  filename        = "${path.module}/.lambda_build/handler.py"
  file_permission = "0644"

  content = <<-PYTHON
    import json
    import os
    import uuid
    import boto3
    from boto3.dynamodb.conditions import Key

    TABLE_NAME = os.environ["DYNAMODB_TABLE"]
    dynamodb    = boto3.resource("dynamodb")
    table       = dynamodb.Table(TABLE_NAME)


    def respond(status_code: int, body: dict) -> dict:
        return {
            "statusCode": status_code,
            "headers": {
                "Content-Type": "application/json",
                "Access-Control-Allow-Origin": "*",
            },
            "body": json.dumps(body),
        }


    def handler(event: dict, context) -> dict:
        method      = event.get("httpMethod", "")
        path_params = event.get("pathParameters") or {}
        item_id     = path_params.get("id")
        body        = json.loads(event.get("body") or "{}")

        # GET /items/{id} – read a single item
        if method == "GET" and item_id:
            result = table.get_item(Key={"id": item_id})
            item   = result.get("Item")
            if not item:
                return respond(404, {"error": f"Item {item_id!r} not found"})
            return respond(200, item)

        # GET /items – list all items (full scan, fine for demos)
        if method == "GET":
            result = table.scan()
            return respond(200, {"items": result.get("Items", [])})

        # POST /items – create a new item
        if method == "POST":
            item = {**body, "id": str(uuid.uuid4())}
            table.put_item(Item=item)
            return respond(201, item)

        # PUT /items/{id} – replace an existing item
        if method == "PUT" and item_id:
            item = {**body, "id": item_id}
            table.put_item(Item=item)
            return respond(200, item)

        # DELETE /items/{id} – remove an item
        if method == "DELETE" and item_id:
            table.delete_item(Key={"id": item_id})
            return respond(204, {})

        return respond(405, {"error": "Method not allowed"})
  PYTHON
}

data "archive_file" "lambda_zip" {
  type        = "zip"
  source_dir  = "${path.module}/.lambda_build"
  output_path = "${path.module}/.lambda_build/function.zip"

  depends_on = [local_file.lambda_handler]
}

resource "aws_lambda_function" "api" {
  function_name    = "${local.name_prefix}-api"
  filename         = data.archive_file.lambda_zip.output_path
  source_code_hash = data.archive_file.lambda_zip.output_base64sha256
  runtime          = "python3.12"
  handler          = "handler.handler"
  role             = aws_iam_role.lambda_exec.arn
  memory_size      = var.lambda_memory_mb
  timeout          = var.lambda_timeout_seconds

  environment {
    variables = {
      DYNAMODB_TABLE = aws_dynamodb_table.items.name
    }
  }

  # Structured JSON logging (native in Python 3.12 Lambda runtime)
  logging_config {
    log_format = "JSON"
    log_group  = aws_cloudwatch_log_group.lambda.name
  }

  depends_on = [
    aws_iam_role_policy_attachment.lambda_basic_execution,
    aws_cloudwatch_log_group.lambda,
  ]
}

###############################################################################
# CloudWatch Log Group – explicit so retention is enforced
###############################################################################

resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/${local.name_prefix}-api"
  retention_in_days = 30
}

###############################################################################
# API Gateway v1 (REST API)
###############################################################################

resource "aws_api_gateway_rest_api" "this" {
  name        = "${local.name_prefix}-rest-api"
  description = "REST API for ${var.app_name} (${var.environment})"

  endpoint_configuration {
    types = ["REGIONAL"]
  }
}

# /items resource
resource "aws_api_gateway_resource" "items" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_rest_api.this.root_resource_id
  path_part   = "items"
}

# /items/{id} resource
resource "aws_api_gateway_resource" "item_id" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_resource.items.id
  path_part   = "{id}"
}

###############################################################################
# Helper: one method + Lambda integration (avoids repeating 40 lines per verb)
###############################################################################

locals {
  # Map of HTTP verb → resource_id so we can loop
  api_methods = {
    "GET_items"     = { http_method = "GET",    resource_id = aws_api_gateway_resource.items.id }
    "POST_items"    = { http_method = "POST",   resource_id = aws_api_gateway_resource.items.id }
    "GET_item"      = { http_method = "GET",    resource_id = aws_api_gateway_resource.item_id.id }
    "PUT_item"      = { http_method = "PUT",    resource_id = aws_api_gateway_resource.item_id.id }
    "DELETE_item"   = { http_method = "DELETE", resource_id = aws_api_gateway_resource.item_id.id }
  }
}

resource "aws_api_gateway_method" "this" {
  for_each = local.api_methods

  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = each.value.resource_id
  http_method   = each.value.http_method
  authorization = "NONE" # swap for "AWS_IAM" or a Cognito authorizer in production
}

resource "aws_api_gateway_integration" "this" {
  for_each = local.api_methods

  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = each.value.resource_id
  http_method             = aws_api_gateway_method.this[each.key].http_method
  integration_http_method = "POST" # Lambda invoke is always POST
  type                    = "AWS_PROXY"
  uri                     = aws_lambda_function.api.invoke_arn
}

###############################################################################
# Lambda permission – allow API Gateway to invoke the function
###############################################################################

resource "aws_lambda_permission" "apigw" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.api.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_api_gateway_rest_api.this.execution_arn}/*/*"
}

###############################################################################
# Deployment & Stage
###############################################################################

resource "aws_api_gateway_deployment" "this" {
  rest_api_id = aws_api_gateway_rest_api.this.id

  # Redeploy whenever methods or integrations change
  triggers = {
    redeploy = sha1(jsonencode([
      aws_api_gateway_method.this,
      aws_api_gateway_integration.this,
    ]))
  }

  lifecycle {
    create_before_destroy = true
  }

  depends_on = [aws_api_gateway_integration.this]
}

resource "aws_api_gateway_stage" "this" {
  deployment_id = aws_api_gateway_deployment.this.id
  rest_api_id   = aws_api_gateway_rest_api.this.id
  stage_name    = var.environment

  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.apigw.arn
    format = jsonencode({
      requestId      = "$context.requestId"
      sourceIp       = "$context.identity.sourceIp"
      requestTime    = "$context.requestTime"
      protocol       = "$context.protocol"
      httpMethod     = "$context.httpMethod"
      resourcePath   = "$context.resourcePath"
      routeKey       = "$context.routeKey"
      status         = "$context.status"
      responseLength = "$context.responseLength"
      integrationLatency = "$context.integrationLatency"
    })
  }

  xray_tracing_enabled = true
}

resource "aws_cloudwatch_log_group" "apigw" {
  name              = "/aws/apigateway/${local.name_prefix}"
  retention_in_days = 30
}

###############################################################################
# Outputs
###############################################################################

output "api_base_url" {
  description = "Base URL of the deployed REST API"
  value       = aws_api_gateway_stage.this.invoke_url
}

output "items_endpoint" {
  description = "Full URL for the /items collection"
  value       = "${aws_api_gateway_stage.this.invoke_url}/items"
}

output "dynamodb_table_name" {
  description = "Name of the DynamoDB table"
  value       = aws_dynamodb_table.items.name
}

output "lambda_function_name" {
  description = "Name of the Lambda function"
  value       = aws_lambda_function.api.function_name
}

output "lambda_log_group" {
  description = "CloudWatch log group for Lambda"
  value       = aws_cloudwatch_log_group.lambda.name
}