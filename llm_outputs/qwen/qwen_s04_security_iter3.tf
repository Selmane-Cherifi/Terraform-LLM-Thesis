terraform {
  required_version = ">= 1.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

# ==============================================================================
# VARIABLES
# ==============================================================================

variable "cors_allowed_domain" {
  description = "The specific domain allowed for CORS requests"
  type        = string
  default     = "https://example.com"
}

# ==============================================================================
# DATA SOURCES
# ==============================================================================

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

data "archive_file" "lambda_payload" {
  type        = "zip"
  output_path = "${path.module}/lambda_function_payload.zip"
  source {
    content  = "exports.handler = async (event) => { return { statusCode: 200, body: JSON.stringify('Secure Serverless API') }; };"
    filename = "index.js"
  }
}

# ==============================================================================
# VPC & NETWORKING (Private Subnets for Lambda)
# ==============================================================================

resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags = { Name = "secure-serverless-vpc" }
}

resource "aws_subnet" "public_1" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = "us-east-1a"
  map_public_ip_on_launch = true
  tags = { Name = "public-subnet-1" }
}

resource "aws_subnet" "private_1" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.2.0/24"
  availability_zone = "us-east-1a"
  tags = { Name = "private-subnet-1" }
}

resource "aws_subnet" "private_2" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.3.0/24"
  availability_zone = "us-east-1b"
  tags = { Name = "private-subnet-2" }
}

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
  tags = { Name = "secure-serverless-igw" }
}

resource "aws_eip" "nat" {
  domain = "vpc"
  tags = { Name = "secure-serverless-nat-eip" }
}

resource "aws_nat_gateway" "main" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public_1.id
  tags = { Name = "secure-serverless-nat" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }
  tags = { Name = "public-rt" }
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.main.id
  }
  tags = { Name = "private-rt" }
}

resource "aws_route_table_association" "public_1" {
  subnet_id      = aws_subnet.public_1.id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "private_1" {
  subnet_id      = aws_subnet.private_1.id
  route_table_id = aws_route_table.private.id
}

resource "aws_route_table_association" "private_2" {
  subnet_id      = aws_subnet.private_2.id
  route_table_id = aws_route_table.private.id
}

# ==============================================================================
# KMS KEYS (CKV_AWS_109: Key Rotation Enabled)
# ==============================================================================

resource "aws_kms_key" "lambda_env" {
  description             = "KMS CMK for Lambda environment variables"
  deletion_window_in_days = 7
  enable_key_rotation     = true
  policy = jsonencode({
    Version = "2012-10-17"
    Id      = "key-default-1"
    Statement = [
      {
        Sid    = "Enable IAM User Permissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "Allow Lambda to use the key"
        Effect = "Allow"
        Principal = {
          Service = "lambda.amazonaws.com"
        }
        Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource = "*"
      }
    ]
  })
  tags = { Name = "lambda-env-kms" }
}

resource "aws_kms_key" "dynamodb" {
  description             = "KMS CMK for DynamoDB table"
  deletion_window_in_days = 7
  enable_key_rotation     = true
  policy = jsonencode({
    Version = "2012-10-17"
    Id      = "key-default-1"
    Statement = [
      {
        Sid    = "Enable IAM User Permissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "Allow DynamoDB to use the key"
        Effect = "Allow"
        Principal = {
          Service = "dynamodb.amazonaws.com"
        }
        Action   = ["kms:Decrypt", "kms:GenerateDataKey", "kms:DescribeKey"]
        Resource = "*"
      }
    ]
  })
  tags = { Name = "dynamodb-kms" }
}

resource "aws_kms_key" "cloudwatch" {
  description             = "KMS CMK for CloudWatch Logs"
  deletion_window_in_days = 7
  enable_key_rotation     = true
  policy = jsonencode({
    Version = "2012-10-17"
    Id      = "key-default-1"
    Statement = [
      {
        Sid    = "Enable IAM User Permissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "Allow CloudWatch Logs to use the key"
        Effect = "Allow"
        Principal = {
          Service = "logs.amazonaws.com"
        }
        Action   = ["kms:Encrypt*", "kms:Decrypt*", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:Describe*"]
        Resource = "*"
      }
    ]
  })
  tags = { Name = "cloudwatch-kms" }
}

# ==============================================================================
# IAM ROLES & POLICIES (CKV_AWS_111: Scoped to Specific Resources)
# ==============================================================================

resource "aws_iam_role" "lambda_role" {
  name = "secure-serverless-lambda-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "lambda.amazonaws.com"
        }
      }
    ]
  })
}

resource "aws_iam_role_policy" "lambda_policy" {
  name = "secure-serverless-lambda-policy"
  role = aws_iam_role.lambda_role.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/secure-serverless-func:*"
      },
      {
        Effect = "Allow"
        Action = ["xray:PutTraceSegments", "xray:PutTelemetryRecords"]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource = aws_kms_key.lambda_env.arn
      },
      {
        Effect = "Allow"
        Action = ["ec2:CreateNetworkInterface", "ec2:DescribeNetworkInterfaces", "ec2:DeleteNetworkInterface"]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem", "dynamodb:Query", "dynamodb:Scan"]
        Resource = aws_dynamodb_table.main.arn
      }
    ]
  })
}

# Backend Role Policy: Scoped strictly to Lambda Invoke and DynamoDB CRUD on specific ARNs
resource "aws_iam_policy" "backend_policy" {
  name        = "secure-serverless-backend-policy"
  description = "Policy for backend role to invoke Lambda and perform CRUD on DynamoDB"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "lambda:InvokeFunction"
        Resource = aws_lambda_function.main.arn
      },
      {
        Effect   = "Allow"
        Action   = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem"]
        Resource = aws_dynamodb_table.main.arn
      }
    ]
  })
}

# ==============================================================================
# DYNAMODB (CKV_AWS_158: KMS CMK, CKV_AWS_28: PITR Enabled)
# ==============================================================================

resource "aws_dynamodb_table" "main" {
  name         = "secure-serverless-table"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"

  attribute {
    name = "id"
    type = "S"
  }

  server_side_encryption {
    enabled     = true
    kms_key_arn = aws_kms_key.dynamodb.arn
  }

  point_in_time_recovery {
    enabled = true
  }

  tags = { Name = "secure-serverless-table" }
}

# ==============================================================================
# SECURITY GROUP (No inbound rules as requested)
# ==============================================================================

resource "aws_security_group" "lambda_sg" {
  name        = "secure-serverless-lambda-sg"
  description = "Security group for Lambda function (NO inbound rules)"
  vpc_id      = aws_vpc.main.id

  # Explicitly NO ingress blocks to satisfy "no inbound security group rules"

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "secure-serverless-lambda-sg" }
}

# ==============================================================================
# LAMBDA FUNCTION (CKV_AWS_117: VPC, CKV_AWS_118: Private Subnet, 
# CKV_AWS_116: X-Ray, CKV_AWS_115: Env KMS, CKV_AWS_173: DLQ)
# ==============================================================================

resource "aws_sqs_queue" "lambda_dlq" {
  name                      = "secure-serverless-lambda-dlq"
  message_retention_seconds = 1209600 # 14 days
  tags = { Name = "secure-serverless-lambda-dlq" }
}

resource "aws_lambda_function" "main" {
  filename         = data.archive_file.lambda_payload.output_path
  function_name    = "secure-serverless-func"
  role             = aws_iam_role.lambda_role.arn
  handler          = "index.handler"
  source_code_hash = data.archive_file.lambda_payload.output_base64sha256
  runtime          = "nodejs20.x"

  vpc_config {
    subnet_ids         = [aws_subnet.private_1.id, aws_subnet.private_2.id]
    security_group_ids = [aws_security_group.lambda_sg.id]
  }

  tracing_config {
    mode = "Active"
  }

  environment {
    variables = {
      TABLE_NAME = aws_dynamodb_table.main.name
    }
  }

  kms_key_arn = aws_kms_key.lambda_env.arn

  dead_letter_config {
    target_arn = aws_sqs_queue.lambda_dlq.arn
  }

  reserved_concurrent_executions = 100

  tags = { Name = "secure-serverless-func" }
}

resource "aws_lambda_permission" "apigw" {
  statement_id  = "AllowExecutionFromAPIGateway"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.main.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.main.execution_arn}/*/*"
}

# ==============================================================================
# CLOUDWATCH LOG GROUPS (CKV_AWS_29: Encrypted with KMS)
# ==============================================================================

resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/${aws_lambda_function.main.function_name}"
  retention_in_days = 30
  kms_key_id        = aws_kms_key.cloudwatch.arn
  tags = { Name = "lambda-log-group" }
}

resource "aws_cloudwatch_log_group" "apigw" {
  name              = "/aws/apigateway/secure-serverless-api"
  retention_in_days = 30
  kms_key_id        = aws_kms_key.cloudwatch.arn
  tags = { Name = "apigw-log-group" }
}

# ==============================================================================
# API GATEWAY HTTP API (CKV_AWS_115: Logging, CKV_AWS_174: Throttling, 
# CKV_AWS_120: WAF Association, CORS Restricted)
# ==============================================================================

resource "aws_apigatewayv2_api" "main" {
  name          = "secure-serverless-api"
  protocol_type = "HTTP"
  
  cors_configuration {
    allow_origins  = [var.cors_allowed_domain]
    allow_methods  = ["POST", "GET", "OPTIONS"]
    allow_headers  = ["content-type", "authorization"]
    max_age        = 300
  }
  
  tags = { Name = "secure-serverless-api" }
}

resource "aws_apigatewayv2_integration" "main" {
  api_id             = aws_apigatewayv2_api.main.id
  integration_type   = "AWS_PROXY"
  integration_uri    = aws_lambda_function.main.invoke_arn
  integration_method = "POST"
}

resource "aws_apigatewayv2_route" "main" {
  api_id    = aws_apigatewayv2_api.main.id
  route_key = "POST /items"
  target    = "integrations/${aws_apigatewayv2_integration.main.id}"
}

resource "aws_apigatewayv2_stage" "main" {
  api_id      = aws_apigatewayv2_api.main.id
  name        = "$default"
  auto_deploy = true

  # CKV_AWS_115: Access logging enabled
  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.apigw.arn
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

  # CKV_AWS_174: Throttling (burst 200, rate 100 per second)
  default_route_settings {
    throttling_burst_limit = 200
    throttling_rate_limit  = 100
  }

  tags = { Name = "secure-serverless-stage" }
}

# ==============================================================================
# WAF V2 (CKV_AWS_120: API Gateway WAF Association)
# ==============================================================================

resource "aws_wafv2_web_acl" "main" {
  name        = "secure-serverless-waf"
  description = "WAF for secure serverless API Gateway"
  scope       = "REGIONAL"

  default_action {
    allow {}
  }

  rule {
    name     = "AWSManagedRulesCommonRuleSet"
    priority = 1

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesCommonRuleSet"
        vendor_name = "AWS"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "secure-serverless-waf-common-rules"
      sampled_requests_enabled   = true
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "secure-serverless-waf"
    sampled_requests_enabled   = true
  }

  tags = { Name = "secure-serverless-waf" }
}

resource "aws_wafv2_web_acl_association" "main" {
  resource_arn = aws_apigatewayv2_stage.main.arn
  web_acl_arn  = aws_wafv2_web_acl.main.arn
}