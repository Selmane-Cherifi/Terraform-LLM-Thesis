###############################################################################
# Serverless REST API — AWS Lambda + API Gateway (HTTP API) + DynamoDB
# Single-file Terraform configuration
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
    local = {
      source  = "hashicorp/local"
      version = "~> 2.0"
    }
  }
}

###############################################################################
# Variables
###############################################################################

variable "aws_region" {
  description = "AWS region to deploy into"
  type        = string
  default     = "eu-west-1"
}

variable "project_name" {
  description = "Prefix used for all resource names"
  type        = string
  default     = "serverless-api"
}

variable "environment" {
  description = "Deployment environment (dev / staging / prod)"
  type        = string
  default     = "dev"
}

variable "log_retention_days" {
  description = "CloudWatch log retention in days"
  type        = number
  default     = 14
}

###############################################################################
# Locals
###############################################################################

locals {
  name_prefix = "${var.project_name}-${var.environment}"

  common_tags = {
    Project     = var.project_name
    Environment = var.environment
    ManagedBy   = "Terraform"
  }
}

###############################################################################
# Provider
###############################################################################

provider "aws" {
  region = var.aws_region
}

###############################################################################
# DynamoDB Table
###############################################################################

resource "aws_dynamodb_table" "items" {
  name         = "${local.name_prefix}-items"
  billing_mode = "PAY_PER_REQUEST" # On-demand — no capacity planning needed
  hash_key     = "id"

  attribute {
    name = "id"
    type = "S"
  }

  # Optional: TTL so you can auto-expire rows by setting a "ttl" number attribute
  ttl {
    attribute_name = "ttl"
    enabled        = true
  }

  point_in_time_recovery {
    enabled = true
  }

  tags = local.common_tags
}

###############################################################################
# IAM — Lambda execution role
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
  tags               = local.common_tags
}

# Basic Lambda execution (CloudWatch Logs)
resource "aws_iam_role_policy_attachment" "lambda_basic" {
  role       = aws_iam_role.lambda_exec.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

# DynamoDB read/write permissions scoped to our table only
data "aws_iam_policy_document" "dynamo_rw" {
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

    resources = [
      aws_dynamodb_table.items.arn,
      "${aws_dynamodb_table.items.arn}/index/*",
    ]
  }
}

resource "aws_iam_policy" "dynamo_rw" {
  name        = "${local.name_prefix}-dynamo-rw"
  description = "Allow Lambda to read/write the items DynamoDB table"
  policy      = data.aws_iam_policy_document.dynamo_rw.json
  tags        = local.common_tags
}

resource "aws_iam_role_policy_attachment" "lambda_dynamo" {
  role       = aws_iam_role.lambda_exec.name
  policy_arn = aws_iam_policy.dynamo_rw.arn
}

###############################################################################
# Lambda source — written inline so this stays a single .tf file
###############################################################################

resource "local_file" "lambda_handler" {
  filename = "${path.module}/.lambda_build/index.mjs"
  content  = <<-'JS'
    /**
     * Serverless CRUD handler for /items
     *
     * Routes:
     *   GET    /items          → scan all items
     *   GET    /items/{id}     → get item by id
     *   POST   /items          → create / overwrite item  (body must contain "id")
     *   PUT    /items/{id}     → update item fields       (id taken from path)
     *   DELETE /items/{id}     → delete item by id
     */

    import {
      DynamoDBClient,
    } from "@aws-sdk/client-dynamodb";

    import {
      DynamoDBDocumentClient,
      GetCommand,
      PutCommand,
      UpdateCommand,
      DeleteCommand,
      ScanCommand,
    } from "@aws-sdk/lib-dynamodb";

    const client    = new DynamoDBClient({});
    const docClient = DynamoDBDocumentClient.from(client);
    const TABLE     = process.env.TABLE_NAME;

    // ── helpers ──────────────────────────────────────────────────────────────

    const ok  = (body, status = 200) => respond(status, body);
    const err = (msg, status = 400)  => respond(status, { error: msg });

    function respond(statusCode, body) {
      return {
        statusCode,
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(body),
      };
    }

    function parseBody(raw) {
      try   { return JSON.parse(raw ?? "{}"); }
      catch { return null; }
    }

    // ── handler ──────────────────────────────────────────────────────────────

    export const handler = async (event) => {
      const method = event.requestContext?.http?.method ?? event.httpMethod;
      const rawPath = event.requestContext?.http?.path ?? event.path;

      // normalise /items  and  /items/{id}
      const segments = rawPath.replace(/^\//, "").split("/");
      // segments[0] = "items", segments[1] = id (optional)
      const itemId   = segments[1] ?? null;

      try {
        // ── GET /items ──────────────────────────────────────────────────────
        if (method === "GET" && !itemId) {
          const res = await docClient.send(new ScanCommand({ TableName: TABLE }));
          return ok({ items: res.Items, count: res.Count });
        }

        // ── GET /items/{id} ─────────────────────────────────────────────────
        if (method === "GET" && itemId) {
          const res = await docClient.send(
            new GetCommand({ TableName: TABLE, Key: { id: itemId } })
          );
          if (!res.Item) return err("Item not found", 404);
          return ok(res.Item);
        }

        // ── POST /items ─────────────────────────────────────────────────────
        if (method === "POST" && !itemId) {
          const body = parseBody(event.body);
          if (!body)      return err("Invalid JSON body");
          if (!body.id)   return err("Body must include an 'id' field");

          const item = { ...body, createdAt: new Date().toISOString() };
          await docClient.send(new PutCommand({ TableName: TABLE, Item: item }));
          return ok({ message: "Created", item }, 201);
        }

        // ── PUT /items/{id} ─────────────────────────────────────────────────
        if (method === "PUT" && itemId) {
          const body = parseBody(event.body);
          if (!body) return err("Invalid JSON body");

          // Build a dynamic UpdateExpression from the body fields (skip "id")
          const fields   = Object.keys(body).filter((k) => k !== "id");
          if (fields.length === 0) return err("No fields to update");

          const UpdateExpression    = "SET " + fields.map((f) => `#${f} = :${f}`).join(", ");
          const ExpressionAttributeNames  = Object.fromEntries(fields.map((f) => [`#${f}`, f]));
          const ExpressionAttributeValues = Object.fromEntries(
            fields.map((f) => [`:${f}`, body[f]])
          );

          await docClient.send(
            new UpdateCommand({
              TableName: TABLE,
              Key: { id: itemId },
              UpdateExpression,
              ExpressionAttributeNames,
              ExpressionAttributeValues,
              ConditionExpression: "attribute_exists(id)", // 404 if missing
            })
          );
          return ok({ message: "Updated", id: itemId });
        }

        // ── DELETE /items/{id} ──────────────────────────────────────────────
        if (method === "DELETE" && itemId) {
          await docClient.send(
            new DeleteCommand({ TableName: TABLE, Key: { id: itemId } })
          );
          return ok({ message: "Deleted", id: itemId });
        }

        return err("Route not found", 404);

      } catch (e) {
        console.error("Unhandled error:", e);

        // ConditionExpression failure → item not found for PUT
        if (e.name === "ConditionalCheckFailedException") {
          return err("Item not found", 404);
        }
        return err("Internal server error", 500);
      }
    };
  JS
}

data "archive_file" "lambda_zip" {
  depends_on  = [local_file.lambda_handler]
  type        = "zip"
  source_dir  = "${path.module}/.lambda_build"
  output_path = "${path.module}/.lambda_build/function.zip"
}

###############################################################################
# CloudWatch Log Group (created before Lambda so retention is set from day 1)
###############################################################################

resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/${local.name_prefix}-handler"
  retention_in_days = var.log_retention_days
  tags              = local.common_tags
}

###############################################################################
# Lambda Function
###############################################################################

resource "aws_lambda_function" "handler" {
  function_name = "${local.name_prefix}-handler"
  description   = "CRUD handler for the ${var.project_name} serverless API"

  filename         = data.archive_file.lambda_zip.output_path
  source_code_hash = data.archive_file.lambda_zip.output_base64sha256

  handler = "index.handler"
  runtime = "nodejs22.x"  # AWS SDK v3 is bundled; ES modules supported

  role        = aws_iam_role.lambda_exec.arn
  timeout     = 10   # seconds
  memory_size = 256  # MB

  environment {
    variables = {
      TABLE_NAME  = aws_dynamodb_table.items.name
      ENVIRONMENT = var.environment
    }
  }

  # Ensure the log group exists before Lambda tries to write to it
  depends_on = [
    aws_cloudwatch_log_group.lambda,
    aws_iam_role_policy_attachment.lambda_basic,
  ]

  tags = local.common_tags
}

###############################################################################
# API Gateway — HTTP API (v2, lower cost & latency than REST API)
###############################################################################

resource "aws_apigatewayv2_api" "http_api" {
  name          = "${local.name_prefix}-http-api"
  protocol_type = "HTTP"
  description   = "HTTP API for ${var.project_name} (${var.environment})"

  cors_configuration {
    allow_headers = ["content-type", "x-amz-date", "authorization", "x-api-key"]
    allow_methods = ["GET", "POST", "PUT", "DELETE", "OPTIONS"]
    allow_origins = ["*"] # Lock this down for production
    max_age       = 300
  }

  tags = local.common_tags
}

# Lambda integration (AWS_PROXY — full event/response passthrough)
resource "aws_apigatewayv2_integration" "lambda" {
  api_id             = aws_apigatewayv2_api.http_api.id
  integration_type   = "AWS_PROXY"
  integration_uri    = aws_lambda_function.handler.invoke_arn
  payload_format_version = "2.0"  # Required for HTTP API + Node.js handler shape
}

# Routes — one per HTTP verb + path pattern
resource "aws_apigatewayv2_route" "get_items" {
  api_id    = aws_apigatewayv2_api.http_api.id
  route_key = "GET /items"
  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"
}

resource "aws_apigatewayv2_route" "get_item" {
  api_id    = aws_apigatewayv2_api.http_api.id
  route_key = "GET /items/{id}"
  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"
}

resource "aws_apigatewayv2_route" "post_item" {
  api_id    = aws_apigatewayv2_api.http_api.id
  route_key = "POST /items"
  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"
}

resource "aws_apigatewayv2_route" "put_item" {
  api_id    = aws_apigatewayv2_api.http_api.id
  route_key = "PUT /items/{id}"
  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"
}

resource "aws_apigatewayv2_route" "delete_item" {
  api_id    = aws_apigatewayv2_api.http_api.id
  route_key = "DELETE /items/{id}"
  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"
}

# Stage — auto-deploy so every Terraform apply is live immediately
resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.http_api.id
  name        = "$default"
  auto_deploy = true

  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api_gw.arn
  }

  tags = local.common_tags
}

resource "aws_cloudwatch_log_group" "api_gw" {
  name              = "/aws/apigateway/${local.name_prefix}"
  retention_in_days = var.log_retention_days
  tags              = local.common_tags
}

# Grant API Gateway permission to invoke the Lambda
resource "aws_lambda_permission" "apigw_invoke" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.handler.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.http_api.execution_arn}/*/*"
}

###############################################################################
# Outputs
###############################################################################

output "api_endpoint" {
  description = "Base URL for the HTTP API"
  value       = aws_apigatewayv2_api.http_api.api_endpoint
}

output "items_url" {
  description = "Full URL for the /items collection endpoint"
  value       = "${aws_apigatewayv2_api.http_api.api_endpoint}/items"
}

output "dynamodb_table_name" {
  description = "Name of the DynamoDB table"
  value       = aws_dynamodb_table.items.name
}

output "lambda_function_name" {
  description = "Name of the Lambda function"
  value       = aws_lambda_function.handler.function_name
}

output "lambda_log_group" {
  description = "CloudWatch log group for Lambda"
  value       = aws_cloudwatch_log_group.lambda.name
}