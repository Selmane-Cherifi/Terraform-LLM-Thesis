terraform {

  required_version = ">= 1.0"

  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = ">= 4.0"

    }

    archive = {

      source  = "hashicorp/archive"

      version = ">= 2.0"

    }

  }

}



provider "aws" {

  region = var.region

}



variable "region" {

  type    = string

  default = "us-east-1"

}



# ------------------------------------------------------------------------------

# Lambda code (Python)

# ------------------------------------------------------------------------------

locals {

  lambda_code = <<-EOT

import json

import os

import boto3



dynamodb = boto3.resource('dynamodb')

table = dynamodb.Table(os.environ['TABLE_NAME'])



def lambda_handler(event, context):

    http_method = event['httpMethod']

    

    if http_method == 'GET':

        item_id = event['pathParameters']['id']

        resp = table.get_item(Key={'id': item_id})

        if 'Item' in resp:

            return {

                'statusCode': 200,

                'body': json.dumps(resp['Item'])

            }

        else:

            return {

                'statusCode': 404,

                'body': json.dumps({'error': 'Item not found'})

            }

    

    elif http_method == 'POST':

        body = json.loads(event['body'])

        if 'id' not in body:

            return {

                'statusCode': 400,

                'body': json.dumps({'error': 'Missing id in request body'})

            }

        table.put_item(Item=body)

        return {

            'statusCode': 201,

            'body': json.dumps(body)

        }

    

    else:

        return {

            'statusCode': 405,

            'body': json.dumps({'error': 'Method not allowed'})

        }

EOT

}



# Package the inline code into a zip file

data "archive_file" "lambda_zip" {

  type        = "zip"

  output_path = "${path.module}/lambda_function.zip"



  source {

    content  = local.lambda_code

    filename = "lambda_function.py"

  }

}



# ------------------------------------------------------------------------------

# DynamoDB table

# ------------------------------------------------------------------------------

resource "aws_dynamodb_table" "items" {

  name           = "ItemsTable"

  billing_mode   = "PAY_PER_REQUEST"

  hash_key       = "id"



  attribute {

    name = "id"

    type = "S"

  }

}



# ------------------------------------------------------------------------------

# IAM role and policy for Lambda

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



resource "aws_iam_policy" "lambda_policy" {

  name        = "serverless-api-lambda-policy"

  description = "Permissions for Lambda to write logs and access DynamoDB"



  policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        Effect = "Allow"

        Action = [

          "logs:CreateLogGroup",

          "logs:CreateLogStream",

          "logs:PutLogEvents"

        ]

        Resource = "arn:aws:logs:*:*:*"

      },

      {

        Effect = "Allow"

        Action = [

          "dynamodb:GetItem",

          "dynamodb:PutItem"

        ]

        Resource = aws_dynamodb_table.items.arn

      }

    ]

  })

}



resource "aws_iam_role_policy_attachment" "lambda_attach" {

  role       = aws_iam_role.lambda_role.name

  policy_arn = aws_iam_policy.lambda_policy.arn

}



# ------------------------------------------------------------------------------

# Lambda function

# ------------------------------------------------------------------------------

resource "aws_lambda_function" "api_handler" {

  function_name    = "ServerlessApiHandler"

  runtime          = "python3.12"

  handler          = "lambda_function.lambda_handler"

  role             = aws_iam_role.lambda_role.arn

  timeout          = 10

  memory_size      = 128



  filename         = data.archive_file.lambda_zip.output_path

  source_code_hash = data.archive_file.lambda_zip.output_base64sha256



  environment {

    variables = {

      TABLE_NAME = aws_dynamodb_table.items.name

    }

  }

}



# ------------------------------------------------------------------------------

# API Gateway (REST API)

# ------------------------------------------------------------------------------

resource "aws_api_gateway_rest_api" "api" {

  name        = "ServerlessAPI"

  description = "Serverless API for reading/writing DynamoDB items"

}



# /items

resource "aws_api_gateway_resource" "items" {

  rest_api_id = aws_api_gateway_rest_api.api.id

  parent_id   = aws_api_gateway_rest_api.api.root_resource_id

  path_part   = "items"

}



# /items/{id}

resource "aws_api_gateway_resource" "item_id" {

  rest_api_id = aws_api_gateway_rest_api.api.id

  parent_id   = aws_api_gateway_resource.items.id

  path_part   = "{id}"

}



# GET /items/{id}

resource "aws_api_gateway_method" "get_item" {

  rest_api_id   = aws_api_gateway_rest_api.api.id

  resource_id   = aws_api_gateway_resource.item_id.id

  http_method   = "GET"

  authorization = "NONE"

}



resource "aws_api_gateway_integration" "get_item" {

  rest_api_id             = aws_api_gateway_rest_api.api.id

  resource_id             = aws_api_gateway_resource.item_id.id

  http_method             = aws_api_gateway_method.get_item.http_method

  integration_http_method = "POST"

  type                    = "AWS_PROXY"

  uri                     = aws_lambda_function.api_handler.invoke_arn

}



# POST /items

resource "aws_api_gateway_method" "post_item" {

  rest_api_id   = aws_api_gateway_rest_api.api.id

  resource_id   = aws_api_gateway_resource.items.id

  http_method   = "POST"

  authorization = "NONE"

}



resource "aws_api_gateway_integration" "post_item" {

  rest_api_id             = aws_api_gateway_rest_api.api.id

  resource_id             = aws_api_gateway_resource.items.id

  http_method             = aws_api_gateway_method.post_item.http_method

  integration_http_method = "POST"

  type                    = "AWS_PROXY"

  uri                     = aws_lambda_function.api_handler.invoke_arn

}



# ------------------------------------------------------------------------------

# Lambda permission for API Gateway

# ------------------------------------------------------------------------------

resource "aws_lambda_permission" "api_gw" {

  statement_id  = "AllowAPIGatewayInvoke"

  action        = "lambda:InvokeFunction"

  function_name = aws_lambda_function.api_handler.function_name

  principal     = "apigateway.amazonaws.com"

  source_arn    = "${aws_api_gateway_rest_api.api.execution_arn}/*/*"

}



# ------------------------------------------------------------------------------

# Deployment and stage

# ------------------------------------------------------------------------------

resource "aws_api_gateway_deployment" "deployment" {

  rest_api_id = aws_api_gateway_rest_api.api.id



  triggers = {

    redeployment = sha1(jsonencode([

      aws_api_gateway_integration.get_item,

      aws_api_gateway_integration.post_item,

      aws_api_gateway_method.get_item,

      aws_api_gateway_method.post_item,

    ]))

  }



  lifecycle {

    create_before_destroy = true

  }

}



resource "aws_api_gateway_stage" "stage" {

  deployment_id = aws_api_gateway_deployment.deployment.id

  rest_api_id   = aws_api_gateway_rest_api.api.id

  stage_name    = "prod"

}



# ------------------------------------------------------------------------------

# Output the invocation URL

# ------------------------------------------------------------------------------

output "api_endpoint" {

  value       = aws_api_gateway_stage.stage.invoke_url

  description = "Base URL of the deployed API"

}