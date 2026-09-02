terraform {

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

  region = "us-east-1" # Change to your preferred region

}



# -----------------------------------------------------------------------------

# 1. Lambda Function Code (Embedded)

# -----------------------------------------------------------------------------

resource "local_file" "lambda_code" {

  filename = "${path.module}/lambda_function.py"

  content  = <<-EOT

import json

import os

import boto3



dynamodb = boto3.resource('dynamodb')

table_name = os.environ.get('TABLE_NAME')

table = dynamodb.Table(table_name)



def lambda_handler(event, context):

    # HTTP API v2 payload format

    method = event['requestContext']['http']['method']

    

    if method == 'GET':

        response = table.scan()

        items = response.get('Items', [])

        return {

            'statusCode': 200,

            'headers': {'Content-Type': 'application/json'},

            'body': json.dumps(items)

        }

        

    elif method == 'POST':

        try:

            body = json.loads(event.get('body', '{}'))

        except json.JSONDecodeError:

            return {'statusCode': 400, 'body': json.dumps({'error': 'Invalid JSON'})}

            

        if 'id' not in body:

            return {'statusCode': 400, 'body': json.dumps({'error': 'Field "id" is required'})}

        

        table.put_item(Item=body)

        return {

            'statusCode': 201,

            'headers': {'Content-Type': 'application/json'},

            'body': json.dumps({'message': 'Item created successfully', 'item': body})

        }

        

    else:

        return {

            'statusCode': 405,

            'headers': {'Content-Type': 'application/json'},

            'body': json.dumps({'error': 'Method not allowed'})

        }

  EOT

}



data "archive_file" "lambda_zip" {

  type        = "zip"

  source_file = local_file.lambda_code.filename

  output_path = "${path.module}/lambda_function.zip"

}



# -----------------------------------------------------------------------------

# 2. DynamoDB Table

# -----------------------------------------------------------------------------

resource "aws_dynamodb_table" "items_table" {

  name         = "serverless-api-items"

  billing_mode = "PAY_PER_REQUEST"

  hash_key     = "id"



  attribute {

    name = "id"

    type = "S"

  }



  tags = {

    Environment = "dev"

  }

}



# -----------------------------------------------------------------------------

# 3. IAM Role & Policies for Lambda

# -----------------------------------------------------------------------------

resource "aws_iam_role" "lambda_exec_role" {

  name = "serverless-api-lambda-role"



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

  name = "serverless-api-lambda-policy"

  role = aws_iam_role.lambda_exec_role.id



  policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        Effect = "Allow"

        Action = [

          "dynamodb:PutItem",

          "dynamodb:GetItem",

          "dynamodb:Scan",

          "dynamodb:Query"

        ]

        Resource = aws_dynamodb_table.items_table.arn

      },

      {

        Effect = "Allow"

        Action = [

          "logs:CreateLogGroup",

          "logs:CreateLogStream",

          "logs:PutLogEvents"

        ]

        Resource = "arn:aws:logs:*:*:*"

      }

    ]

  })

}



# -----------------------------------------------------------------------------

# 4. Lambda Function

# -----------------------------------------------------------------------------

resource "aws_lambda_function" "api_handler" {

  filename         = data.archive_file.lambda_zip.output_path

  function_name    = "serverless-api-handler"

  role             = aws_iam_role.lambda_exec_role.arn

  handler          = "lambda_function.lambda_handler"

  runtime          = "python3.12"

  source_code_hash = data.archive_file.lambda_zip.output_base64sha256



  environment {

    variables = {

      TABLE_NAME = aws_dynamodb_table.items_table.name

    }

  }



  # Ensure IAM policy is attached before Lambda is created

  depends_on = [aws_iam_role_policy.lambda_policy]

}



# -----------------------------------------------------------------------------

# 5. API Gateway (HTTP API v2)

# -----------------------------------------------------------------------------

resource "aws_apigatewayv2_api" "main" {

  name          = "serverless-api"

  protocol_type = "HTTP"

}



resource "aws_apigatewayv2_integration" "lambda_integration" {

  api_id             = aws_apigatewayv2_api.main.id

  integration_type   = "AWS_PROXY"

  integration_uri    = aws_lambda_function.api_handler.invoke_arn

  payload_format_version = "2.0"

}



resource "aws_apigatewayv2_route" "get_items" {

  api_id    = aws_apigatewayv2_api.main.id

  route_key = "GET /items"

  target    = "integrations/${aws_apigatewayv2_integration.lambda_integration.id}"

}



resource "aws_apigatewayv2_route" "post_items" {

  api_id    = aws_apigatewayv2_api.main.id

  route_key = "POST /items"

  target    = "integrations/${aws_apigatewayv2_integration.lambda_integration.id}"

}



resource "aws_apigatewayv2_stage" "default" {

  api_id      = aws_apigatewayv2_api.main.id

  name        = "$default"

  auto_deploy = true

}



# -----------------------------------------------------------------------------

# 6. Lambda Permission (Allow API Gateway to invoke Lambda)

# -----------------------------------------------------------------------------

resource "aws_lambda_permission" "apigw" {

  statement_id  = "AllowExecutionFromAPIGateway"

  action        = "lambda:InvokeFunction"

  function_name = aws_lambda_function.api_handler.function_name

  principal     = "apigateway.amazonaws.com"

  source_arn    = "${aws_apigatewayv2_api.main.execution_arn}/*/*"

}



# -----------------------------------------------------------------------------

# 7. Outputs

# -----------------------------------------------------------------------------

output "api_endpoint" {

  description = "The base URL of the deployed HTTP API"

  value       = aws_apigatewayv2_stage.default.invoke_url

}



output "dynamodb_table_name" {

  description = "The name of the created DynamoDB table"

  value       = aws_dynamodb_table.items_table.name

}