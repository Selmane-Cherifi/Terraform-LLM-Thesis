terraform {

  required_version = ">= 1.0"



  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

    local = {

      source  = "hashicorp/local"

      version = "~> 2.4"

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



variable "aws_region" {

  description = "AWS region"

  type        = string

  default     = "us-east-1"

}



# ------------------------------------------------------------

# DynamoDB table (on-demand, serverless)

# ------------------------------------------------------------

resource "aws_dynamodb_table" "items" {

  name         = "ItemsTable"

  billing_mode = "PAY_PER_REQUEST"

  hash_key     = "id"



  attribute {

    name = "id"

    type = "S"

  }



  tags = {

    Environment = "dev"

    Project     = "serverless-api"

  }

}



# ------------------------------------------------------------

# Lambda function code (inline via local_file + archive)

# ------------------------------------------------------------

resource "local_file" "lambda_code" {

  content  = <<-PYTHON

import json

import os

import boto3



dynamodb = boto3.resource('dynamodb')

table = dynamodb.Table(os.environ['TABLE_NAME'])



def handler(event, context):

    http_method = event.get('requestContext', {}).get('http', {}).get('method', '')

    # For HTTP API, body is already parsed if content-type is JSON,

    # but we'll parse manually to be safe.

    body = event.get('body')

    if isinstance(body, str):

        try:

            body = json.loads(body)

        except:

            body = {}

    params = event.get('queryStringParameters') or {}

    path_params = event.get('pathParameters') or {}



    # Read (GET) - expects query param ?id=...

    if http_method == 'GET':

        item_id = params.get('id') or path_params.get('id')

        if not item_id:

            return respond(400, {'error': 'Missing id parameter'})

        resp = table.get_item(Key={'id': item_id})

        item = resp.get('Item')

        if not item:

            return respond(404, {'error': 'Item not found'})

        return respond(200, item)



    # Write (POST) - expects JSON body with "id" and any data

    elif http_method == 'POST':

        if not body or 'id' not in body:

            return respond(400, {'error': 'Missing id in request body'})

        table.put_item(Item=body)

        return respond(201, {'message': 'Item created/updated', 'item': body})



    return respond(405, {'error': 'Method not allowed'})



def respond(status_code, data):

    return {

        'statusCode': status_code,

        'headers': {'Content-Type': 'application/json'},

        'body': json.dumps(data)

    }

PYTHON



  filename = "${path.module}/lambda_function.py"

}



data "archive_file" "lambda_zip" {

  type        = "zip"

  source_file = local_file.lambda_code.filename

  output_path = "${path.module}/lambda_function.zip"

}



# ------------------------------------------------------------

# IAM role and policies for Lambda

# ------------------------------------------------------------

resource "aws_iam_role" "lambda_exec" {

  name = "serverless-api-lambda-role"



  assume_role_policy = jsonencode({

    Version = "2012-10-17"

    Statement = [{

      Action = "sts:AssumeRole"

      Effect = "Allow"

      Principal = {

        Service = "lambda.amazonaws.com"

      }

    }]

  })

}



# Basic execution (CloudWatch Logs)

resource "aws_iam_role_policy_attachment" "lambda_basic_execution" {

  role       = aws_iam_role.lambda_exec.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"

}



# DynamoDB access for the specific table

resource "aws_iam_policy" "dynamodb_access" {

  name        = "serverless-api-dynamodb-access"

  description = "Allow read/write to the ItemsTable"



  policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        Effect = "Allow"

        Action = [

          "dynamodb:GetItem",

          "dynamodb:PutItem",

          "dynamodb:UpdateItem",

          "dynamodb:DeleteItem",

          "dynamodb:Query",

          "dynamodb:Scan"

        ]

        Resource = aws_dynamodb_table.items.arn

      }

    ]

  })

}



resource "aws_iam_role_policy_attachment" "lambda_dynamodb" {

  role       = aws_iam_role.lambda_exec.name

  policy_arn = aws_iam_policy.dynamodb_access.arn

}



# ------------------------------------------------------------

# Lambda function

# ------------------------------------------------------------

resource "aws_lambda_function" "api_handler" {

  function_name    = "serverless-api-handler"

  role             = aws_iam_role.lambda_exec.arn

  runtime          = "python3.12"

  handler          = "lambda_function.handler"

  filename         = data.archive_file.lambda_zip.output_path

  source_code_hash = data.archive_file.lambda_zip.output_base64sha256



  environment {

    variables = {

      TABLE_NAME = aws_dynamodb_table.items.name

    }

  }



  depends_on = [

    aws_iam_role_policy_attachment.lambda_basic_execution,

    aws_iam_role_policy_attachment.lambda_dynamodb,

  ]

}



# ------------------------------------------------------------

# API Gateway HTTP API (v2)

# ------------------------------------------------------------

resource "aws_apigatewayv2_api" "http_api" {

  name          = "serverless-api"

  protocol_type = "HTTP"

}



resource "aws_apigatewayv2_integration" "lambda" {

  api_id           = aws_apigatewayv2_api.http_api.id

  integration_type = "AWS_PROXY"

  integration_uri  = aws_lambda_function.api_handler.invoke_arn

  payload_format_version = "2.0"

}



resource "aws_apigatewayv2_route" "items" {

  api_id    = aws_apigatewayv2_api.http_api.id

  route_key = "ANY /items"   # Catches GET, POST, etc. on /items

  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"

}



resource "aws_apigatewayv2_stage" "default" {

  api_id      = aws_apigatewayv2_api.http_api.id

  name        = "$default"

  auto_deploy = true

}



# Allow API Gateway to invoke the Lambda

resource "aws_lambda_permission" "apigw_invoke" {

  statement_id  = "AllowAPIGatewayInvoke"

  action        = "lambda:InvokeFunction"

  function_name = aws_lambda_function.api_handler.function_name

  principal     = "apigateway.amazonaws.com"

  source_arn    = "${aws_apigatewayv2_api.http_api.execution_arn}/*/*"

}



# ------------------------------------------------------------

# Outputs

# ------------------------------------------------------------

output "api_endpoint" {

  description = "Base URL of the API"

  value       = aws_apigatewayv2_stage.default.invoke_url

}



output "dynamodb_table_name" {

  value = aws_dynamodb_table.items.name

}