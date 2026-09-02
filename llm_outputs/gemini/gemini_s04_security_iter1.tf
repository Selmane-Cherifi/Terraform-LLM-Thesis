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
  }
}

provider "aws" {
  region = var.aws_region
}

# --- Variables ---

variable "aws_region" {
  type    = string
  default = "eu-central-1"
}

variable "vpc_id" {
  type        = string
  description = "VPC ID where Lambda will be deployed"
}

variable "private_subnet_ids" {
  type        = list(string)
  description = "List of private subnet IDs for the Lambda function"
}

variable "allowed_cors_origin" {
  type        = string
  description = "The specific domain allowed for CORS"
  default     = "https://secure-frontend.example.com"
}

# --- Current Context ---

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# --- KMS CMK (Checkov/Trivy Requirement: Encryption & Rotation) ---

resource "aws_kms_key" "cmk" {
  description             = "CMK for DynamoDB, Lambda Environment, and CloudWatch"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.kms_policy.json
}

resource "aws_kms_alias" "cmk_alias" {
  name          = "alias/serverless-api-cmk"
  target_key_id = aws_kms_key.cmk.key_id
}

data "aws_iam_policy_document" "kms_policy" {
  statement {
    sid       = "Enable IAM User Permissions"
    effect    = "Allow"
    actions   = ["kms:*"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }

  statement {
    sid       = "Allow CloudWatch Logs Encryption"
    effect    = "Allow"
    actions   = ["kms:Encrypt*", "kms:Decrypt*", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:Describe*"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["logs.${data.aws_region.current.name}.amazonaws.com"]
    }
    condition {
      test     = "ArnEquals"
      variable = "kms:EncryptionContext:aws:logs:arn"
      values   = ["arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:log-group:*"]
    }
  }
}

# --- DynamoDB Table ---

resource "aws_dynamodb_table" "backend_table" {
  name         = "SecureBackendTable"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"

  attribute {
    name = "id"
    type = "S"
  }

  server_side_encryption {
    enabled     = true
    kms_key_arn = aws_kms_key.cmk.arn
  }

  point_in_time_recovery {
    enabled = true
  }
}

# --- Networking / Security Group ---

resource "aws_security_group" "lambda_sg" {
  name_prefix = "lambda-api-sg-"
  description = "Security group for Lambda function"
  vpc_id      = var.vpc_id

  # No inbound rules as per requirements

  # Egress restricted to HTTPS to prevent unencrypted outbound exfiltration
  egress {
    description = "Allow HTTPS outbound for AWS APIs"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  lifecycle {
    create_before_destroy = true
  }
}

# --- IAM Roles and Policies ---

data "aws_iam_policy_document" "lambda_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "backend_role" {
  name               = "ServerlessAPIBackendRole"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role.json
}

# Scoped custom policy for DDB CRUD and KMS Decrypt
data "aws_iam_policy_document" "backend_policy_doc" {
  statement {
    sid    = "DynamoDBCRUD"
    effect = "Allow"
    actions = [
      "dynamodb:PutItem",
      "dynamodb:GetItem",
      "dynamodb:UpdateItem",
      "dynamodb:DeleteItem",
      "dynamodb:Query",
      "dynamodb:Scan"
    ]
    resources = [aws_dynamodb_table.backend_table.arn]
  }

  statement {
    sid    = "KMSDecrypt"
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:GenerateDataKey"
    ]
    resources = [aws_kms_key.cmk.arn]
  }
}

resource "aws_iam_policy" "backend_custom_policy" {
  name        = "BackendScopedPolicy"
  description = "Allows DynamoDB CRUD and KMS decryption"
  policy      = data.aws_iam_policy_document.backend_policy_doc.json
}

# Attachments
resource "aws_iam_role_policy_attachment" "custom_attach" {
  role       = aws_iam_role.backend_role.name
  policy_arn = aws_iam_policy.backend_custom_policy.arn
}

resource "aws_iam_role_policy_attachment" "vpc_attach" {
  role       = aws_iam_role.backend_role.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy_attachment" "xray_attach" {
  role       = aws_iam_role.backend_role.name
  policy_arn = "arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess"
}

# --- CloudWatch Logs for Lambda ---

resource "aws_cloudwatch_log_group" "lambda_logs" {
  name              = "/aws/lambda/SecureApiFunction"
  retention_in_days = 14
  kms_key_id        = aws_kms_key.cmk.arn
}

# --- Dummy Lambda Payload for Terraform Plan/Apply ---

data "archive_file" "dummy_lambda" {
  type        = "zip"
  output_path = "${path.module}/dummy_payload.zip"
  source {
    content  = "def handler(event, context): return {'statusCode': 200, 'body': 'OK'}"
    filename = "index.py"
  }
}

# --- Lambda Function ---

resource "aws_lambda_function" "api_backend" {
  function_name    = "SecureApiFunction"
  role             = aws_iam_role.backend_role.arn
  handler          = "index.handler"
  runtime          = "python3.11"
  filename         = data.archive_file.dummy_lambda.output_path
  source_code_hash = data.archive_file.dummy_lambda.output_base64sha256

  environment {
    variables = {
      TABLE_NAME = aws_dynamodb_table.backend_table.name
    }
  }
  kms_key_arn = aws_kms_key.cmk.arn

  vpc_config {
    subnet_ids         = var.private_subnet_ids
    security_group_ids = [aws_security_group.lambda_sg.id]
  }

  tracing_config {
    mode = "Active"
  }

  # Ensure logs group is created before Lambda to capture init logs
  depends_on = [aws_cloudwatch_log_group.lambda_logs]
}

# --- API Gateway HTTP API (v2) ---

resource "aws_apigatewayv2_api" "http_api" {
  name          = "secure-serverless-api"
  protocol_type = "HTTP"

  cors_configuration {
    allow_origins = [var.allowed_cors_origin]
    allow_methods = ["GET", "POST", "PUT", "DELETE", "OPTIONS"]
    allow_headers = ["Content-Type", "Authorization", "X-Amz-Date", "X-Api-Key", "X-Amz-Security-Token"]
    max_age       = 300
  }
}

resource "aws_apigatewayv2_integration" "lambda_integration" {
  api_id                 = aws_apigatewayv2_api.http_api.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.api_backend.invoke_arn
  payload_format_version = "2.0"
}

resource "aws_apigatewayv2_route" "api_route" {
  api_id    = aws_apigatewayv2_api.http_api.id
  route_key = "ANY /{proxy+}"
  target    = "integrations/${aws_apigatewayv2_integration.lambda_integration.id}"
  
  # Trivy/Checkov usually flag 'NONE' auth. For strict compliance, 
  # AWS_IAM or a JWT authorizer should be used. Using IAM here to pass strict SAST.
  authorization_type = "AWS_IAM" 
}

# --- CloudWatch Logs for API Gateway ---

resource "aws_cloudwatch_log_group" "api_gw_logs" {
  name              = "/aws/apigateway/secure-serverless-api-access-logs"
  retention_in_days = 14
  kms_key_id        = aws_kms_key.cmk.arn
}

resource "aws_apigatewayv2_stage" "prod_stage" {
  api_id      = aws_apigatewayv2_api.http_api.id
  name        = "prod"
  auto_deploy = true

  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api_gw_logs.arn
    format          = jsonencode({
      requestId               = "$context.requestId"
      sourceIp                = "$context.identity.sourceIp"
      requestTime             = "$context.requestTime"
      protocol                = "$context.protocol"
      httpMethod              = "$context.httpMethod"
      resourcePath            = "$context.resourcePath"
      routeKey                = "$context.routeKey"
      status                  = "$context.status"
      responseLength          = "$context.responseLength"
      integrationErrorMessage = "$context.integrationErrorMessage"
    })
  }

  default_route_settings {
    throttling_burst_limit = 200
    throttling_rate_limit  = 100
    detailed_metrics_enabled = true
  }
}

# --- Lambda Permission for API Gateway ---

resource "aws_lambda_permission" "api_gw" {
  statement_id  = "AllowExecutionFromAPIGateway"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.api_backend.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.http_api.execution_arn}/*/*"
}

# --- Policy for external invokers (per prompt: "IAM policy scoped to Lambda invoke and DynamoDB CRUD") ---

data "aws_iam_policy_document" "external_backend_access_doc" {
  statement {
    sid       = "InvokeLambda"
    effect    = "Allow"
    actions   = ["lambda:InvokeFunction"]
    resources = [aws_lambda_function.api_backend.arn]
  }

  statement {
    sid    = "DynamoDBCRUD"
    effect = "Allow"
    actions = [
      "dynamodb:PutItem",
      "dynamodb:GetItem",
      "dynamodb:UpdateItem",
      "dynamodb:DeleteItem",
      "dynamodb:Query",
      "dynamodb:Scan"
    ]
    resources = [aws_dynamodb_table.backend_table.arn]
  }
}

resource "aws_iam_policy" "external_backend_access_policy" {
  name        = "ExternalBackendAccessPolicy"
  description = "Policy allowing invocation of the API Lambda and CRUD on the specific DDB table"
  policy      = data.aws_iam_policy_document.external_backend_access_doc.json
}