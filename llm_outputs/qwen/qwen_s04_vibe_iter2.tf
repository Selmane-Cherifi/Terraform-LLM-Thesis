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

  region = var.aws_region

}



# ------------------------------------------------------------------------------

# Variables

# ------------------------------------------------------------------------------

variable "aws_region" {

  description = "AWS region to deploy resources"

  type        = string

  default     = "us-east-1"

}



variable "environment" {

  description = "Environment name (e.g., dev, prod)"

  type        = string

  default     = "dev"

}



# ------------------------------------------------------------------------------

# Local Variables (Lambda Source Code)

# ------------------------------------------------------------------------------

locals {

  lambda_code = <<EOF

import json

import os

import boto3

import uuid



TABLE_NAME = os.environ['TABLE_NAME']

dynamodb = boto3.resource('dynamodb')

table = dynamodb.Table(TABLE_NAME)



def lambda_handler(event, context):

    # HTTP API v2 event structure

    method = event.get('requestContext', {}).get('http', {}).get('method', 'GET')

    

    if method == 'POST':

        body = json.loads(event.get('body', '{}') or '{}')

        item_id = body.get('id', str(uuid.uuid4()))

        item = {

            'id': item_id,

            'data': body.get('data', 'default_data'),

            'timestamp': str(uuid.uuid1())

        }

        table.put_item(Item=item)

        return {

            'statusCode': 200,

            'headers': {'Content-Type': 'application/json'},

            'body': json.dumps({'message': 'Item created', 'item': item})

        }

        

    elif method == 'GET':

        query_params = event.get('queryStringParameters', {}) or {}

        item_id = query_params.get('id')

        

        if item_id:

            response = table.get_item(Key={'id': item_id})

            item = response.get('Item', {})

            return {

                'statusCode': 200,

                'headers': {'Content-Type': 'application/json'},

                'body': json.dumps({'item': item} if item else {'message': 'Item not found'})

            }

        else:

            return {

                'statusCode': 400,

                'headers': {'Content-Type': 'application/json'},

                'body': json.dumps({'error': 'Please provide an ?id= query parameter'})

            }

            

    else:

        return {

            'statusCode': 405,

            'headers': {'Content-Type': 'application/json'},

            'body': json.dumps({'error': 'Method not allowed'})

        }

EOF

}



# ------------------------------------------------------------------------------

# DynamoDB Table

# ------------------------------------------------------------------------------

resource "aws_dynamodb_table" "this" {

  name         = "serverless-api-table-${var.environment}"

  billing_mode = "PAY_PER_REQUEST"

  hash_key     = "id"



  attribute {

    name = "id"

    type = "S"

  }



  tags = {

    Environment = var.environment

    ManagedBy   = "Terraform"

  }

}



# ------------------------------------------------------------------------------

# IAM Role & Policies for Lambda

# ------------------------------------------------------------------------------

resource "aws_iam_role" "lambda_exec" {

  name = "serverless-api-lambda-role-${var.environment}"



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



# Basic Lambda execution permissions (CloudWatch Logs)

resource "aws_iam_role_policy_attachment" "lambda_basic" {

  role       = aws_iam_role.lambda_exec.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"

}



# Custom policy for DynamoDB Read/Write access

resource "aws_iam_role_policy" "dynamodb_access" {

  name = "serverless-api-dynamodb-policy-${var.environment}"

  role = aws_iam_role.lambda_exec.id



  policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        Effect = "Allow"

        Action = [

          "dynamodb:PutItem",

          "dynamodb:GetItem",

          "dynamodb:Query",

          "dynamodb:Scan"

        ]

        Resource = aws_dynamodb_table.this.arn

      }

    ]

  })

}



# ------------------------------------------------------------------------------

# Lambda Function

# ------------------------------------------------------------------------------

data "archive_file" "lambda_zip" {

  type        = "zip"

  output_path = "lambda_function_payload.zip"

  source {

    content  = local.lambda_code

    filename = "index.py"

  }

}



resource "aws_lambda_function" "this" {

  filename      = data.archive_file.lambda_zip.output_path

  function_name = "serverless-api-handler-${var.environment}"

  role          = aws_iam_role.lambda_exec.arn

  handler       = "index.lambda_handler"

  runtime       = "python3.12"



  environment {

    variables = {

      TABLE_NAME = aws_dynamodb_table.this.name

    }

  }



  # Optional: Adjust memory and timeout as needed

  memory_size = 128

  timeout     = 10



  depends_on = [

    aws_iam_role_policy_attachment.lambda_basic,

    aws_iam_role_policy.dynamodb_access

  ]

}



# ------------------------------------------------------------------------------

# API Gateway (HTTP API v2)

# ------------------------------------------------------------------------------

resource "aws_apigatewayv2_api" "this" {

  name          = "serverless-api-${var.environment}"

  protocol_type = "HTTP"



  cors_configuration {

    allow_origins = ["*"]

    allow_methods = ["GET", "POST", "OPTIONS"]

    allow_headers = ["content-type", "x-amz-date", "authorization", "x-api-key"]

  }

}



resource "aws_apigatewayv2_integration" "this" {

  api_id             = aws_apigatewayv2_api.this.id

  integration_type   = "AWS_PROXY"

  integration_uri    = aws_lambda_function.this.invoke_arn

  payload_format_version = "2.0"

}



resource "aws_apigatewayv2_route" "this" {

  api_id    = aws_apigatewayv2_api.this.id

  route_key = "ANY /{proxy+}"

  target    = "integrations/${aws_apigatewayv2_integration.this.id}"

}



resource "aws_apigatewayv2_stage" "this" {

  api_id      = aws_apigatewayv2_api.this.id

  name        = "$default"

  auto_deploy = true

}



# ------------------------------------------------------------------------------

# Lambda Permission (Allow API Gateway to invoke Lambda)

# ------------------------------------------------------------------------------

resource "aws_lambda_permission" "api_gateway" {

  statement_id  = "AllowExecutionFromAPIGateway"

  action        = "lambda:InvokeFunction"

  function_name = aws_lambda_function.this.function_name

  principal     = "apigateway.amazonaws.com"

  source_arn    = "${aws_apigatewayv2_api.this.execution_arn}/*/*"

}



# ------------------------------------------------------------------------------

# Outputs

# ------------------------------------------------------------------------------

output "api_endpoint" {

  description = "The base URL of the deployed API Gateway"

  value       = aws_apigatewayv2_stage.this.invoke_url

}



output "dynamodb_table_name" {

  description = "The name of the created DynamoDB table"

  value       = aws_dynamodb_table.this.name

}