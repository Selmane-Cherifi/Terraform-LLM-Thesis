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

  region = "us-east-1" # Change to your preferred region

}



# ------------------------------------------------------------------------------

# 1. DynamoDB Table

# ------------------------------------------------------------------------------

resource "aws_dynamodb_table" "api_table" {

  name         = "serverless-api-table"

  billing_mode = "PAY_PER_REQUEST" # On-demand pricing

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



# ------------------------------------------------------------------------------

# 2. IAM Role and Policy for Lambda

# ------------------------------------------------------------------------------

resource "aws_iam_role" "lambda_role" {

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

  role = aws_iam_role.lambda_role.id



  policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        # Allow Lambda to read/write to the specific DynamoDB table

        Effect = "Allow"

        Action = [

          "dynamodb:PutItem",

          "dynamodb:GetItem",

          "dynamodb:UpdateItem",

          "dynamodb:DeleteItem",

          "dynamodb:Query",

          "dynamodb:Scan"

        ]

        Resource = aws_dynamodb_table.api_table.arn

      },

      {

        # Allow Lambda to write logs to CloudWatch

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



# ------------------------------------------------------------------------------

# 3. Lambda Function (with inline Python code)

# ------------------------------------------------------------------------------

data "archive_file" "lambda_zip" {

  type        = "zip"

  output_path = "lambda_function_payload.zip"

  

  source {

    content = <<EOF

import json

import os

import boto3

import uuid



dynamodb = boto3.resource('dynamodb')

table = dynamodb.Table(os.environ['DYNAMODB_TABLE'])



def lambda_handler(event, context):

    try:

        # Parse incoming JSON body

        body = json.loads(event.get('body', '{}')) if event.get('body') else {}

        item_id = body.get('id', str(uuid.uuid4()))

        item_data = body.get('data', 'default_value')

        

        # Write to DynamoDB

        table.put_item(Item={'id': item_id, 'data': item_data})

        

        # Read from DynamoDB to verify

        response = table.get_item(Key={'id': item_id})

        

        return {

            'statusCode': 200,

            'headers': {

                'Content-Type': 'application/json',

                'Access-Control-Allow-Origin': '*'

            },

            'body': json.dumps({

                'message': 'Successfully wrote and read item',

                'item': response.get('Item')

            })

        }

    except Exception as e:

        return {

            'statusCode': 500,

            'headers': {

                'Content-Type': 'application/json',

                'Access-Control-Allow-Origin': '*'

            },

            'body': json.dumps({'error': str(e)})

        }

EOF

    filename = "index.py"

  }

}



resource "aws_lambda_function" "api_lambda" {

  function_name    = "serverless-api-lambda"

  role             = aws_iam_role.lambda_role.arn

  handler          = "index.lambda_handler"

  runtime          = "python3.12"

  filename         = data.archive_file.lambda_zip.output_path

  source_code_hash = data.archive_file.lambda_zip.output_base64sha256



  environment {

    variables = {

      DYNAMODB_TABLE = aws_dynamodb_table.api_table.name

    }

  }



  tags = {

    Project = "serverless-api"

  }

}



# ------------------------------------------------------------------------------

# 4. API Gateway

# ------------------------------------------------------------------------------

resource "aws_api_gateway_rest_api" "api" {

  name        = "serverless-api"

  description = "Serverless API triggering Lambda and DynamoDB"

}



resource "aws_api_gateway_resource" "items_resource" {

  rest_api_id = aws_api_gateway_rest_api.api.id

  parent_id   = aws_api_gateway_rest_api.api.root_resource_id

  path_part   = "items"

}



resource "aws_api_gateway_method" "post_method" {

  rest_api_id   = aws_api_gateway_rest_api.api.id

  resource_id   = aws_api_gateway_resource.items_resource.id

  http_method   = "POST"

  authorization = "NONE"

}



resource "aws_api_gateway_integration" "lambda_integration" {

  rest_api_id             = aws_api_gateway_rest_api.api.id

  resource_id             = aws_api_gateway_resource.items_resource.id

  http_method             = aws_api_gateway_method.post_method.http_method

  integration_http_method = "POST"

  type                    = "AWS_PROXY"

  uri                     = aws_lambda_function.api_lambda.invoke_arn

}



resource "aws_api_gateway_deployment" "api_deployment" {

  rest_api_id = aws_api_gateway_rest_api.api.id



  # Force redeployment when the API configuration changes

  triggers = {

    redeployment = sha1(jsonencode([

      aws_api_gateway_resource.items_resource.id,

      aws_api_gateway_method.post_method.id,

      aws_api_gateway_integration.lambda_integration.id,

    ]))

  }



  lifecycle {

    create_before_destroy = true

  }



  depends_on = [aws_api_gateway_integration.lambda_integration]

}



resource "aws_api_gateway_stage" "api_stage" {

  deployment_id = aws_api_gateway_deployment.api_deployment.id

  rest_api_id   = aws_api_gateway_rest_api.api.id

  stage_name    = "prod"

}



# ------------------------------------------------------------------------------

# 5. Lambda Permission for API Gateway

# ------------------------------------------------------------------------------

resource "aws_lambda_permission" "api_gateway" {

  statement_id  = "AllowExecutionFromAPIGateway"

  action        = "lambda:InvokeFunction"

  function_name = aws_lambda_function.api_lambda.function_name

  principal     = "apigateway.amazonaws.com"

  source_arn    = "${aws_api_gateway_rest_api.api.execution_arn}/*/*"

}



# ------------------------------------------------------------------------------

# 6. Outputs

# ------------------------------------------------------------------------------

output "api_endpoint" {

  description = "The URL to trigger the serverless API"

  value       = "${aws_api_gateway_stage.api_stage.invoke_url}/items"

}



output "dynamodb_table_name" {

  description = "The name of the created DynamoDB table"

  value       = aws_dynamodb_table.api_table.name

}