terraform {

  required_version = ">= 1.5.0"



  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 6.0"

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

  description = "AWS region to deploy into"

  type        = string

  default     = "us-east-1"

}



variable "api_name" {

  description = "Name of the HTTP API"

  type        = string

  default     = "serverless-items-api"

}



variable "lambda_name" {

  description = "Name of the Lambda function"

  type        = string

  default     = "serverless-items-handler"

}



variable "table_name" {

  description = "Name of the DynamoDB table"

  type        = string

  default     = "serverless-items"

}



data "archive_file" "lambda_zip" {

  type        = "zip"

  source_dir  = "${path.module}/lambda"

  output_path = "${path.module}/lambda.zip"

}



resource "aws_dynamodb_table" "items" {

  name         = var.table_name

  billing_mode = "PAY_PER_REQUEST"

  hash_key     = "id"



  attribute {

    name = "id"

    type = "S"

  }

}



resource "aws_iam_role" "lambda_exec" {

  name = "${var.lambda_name}-exec-role"



  assume_role_policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        Effect = "Allow"

        Principal = {

          Service = "lambda.amazonaws.com"

        }

        Action = "sts:AssumeRole"

      }

    ]

  })

}



resource "aws_iam_role_policy" "lambda_exec" {

  name = "${var.lambda_name}-inline-policy"

  role = aws_iam_role.lambda_exec.id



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

          "dynamodb:Scan",

          "dynamodb:Query"

        ]

        Resource = [

          aws_dynamodb_table.items.arn

        ]

      },

      {

        Effect = "Allow"

        Action = [

          "logs:CreateLogGroup",

          "logs:CreateLogStream",

          "logs:PutLogEvents"

        ]

        Resource = "*"

      }

    ]

  })

}



resource "aws_lambda_function" "api" {

  function_name = var.lambda_name

  role          = aws_iam_role.lambda_exec.arn

  handler       = "index.handler"

  runtime       = "nodejs20.x"



  filename         = data.archive_file.lambda_zip.output_path

  source_code_hash  = data.archive_file.lambda_zip.output_base64sha256

  timeout           = 10

  memory_size       = 128



  environment {

    variables = {

      TABLE_NAME = aws_dynamodb_table.items.name

    }

  }



  depends_on = [aws_iam_role_policy.lambda_exec]

}



resource "aws_lambda_permission" "allow_apigw" {

  statement_id  = "AllowAPIGatewayInvoke"

  action        = "lambda:InvokeFunction"

  function_name = aws_lambda_function.api.function_name

  principal     = "apigateway.amazonaws.com"

  source_arn    = "${aws_apigatewayv2_api.http_api.execution_arn}/*/*"

}



resource "aws_apigatewayv2_api" "http_api" {

  name          = var.api_name

  protocol_type = "HTTP"

}



resource "aws_apigatewayv2_integration" "lambda" {

  api_id                 = aws_apigatewayv2_api.http_api.id

  integration_type       = "AWS_PROXY"

  integration_uri        = aws_lambda_function.api.invoke_arn

  payload_format_version = "2.0"

}



resource "aws_apigatewayv2_route" "items" {

  api_id    = aws_apigatewayv2_api.http_api.id

  route_key = "ANY /items"

  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"

}



resource "aws_apigatewayv2_stage" "default" {

  api_id      = aws_apigatewayv2_api.http_api.id

  name        = "$default"

  auto_deploy = true

}



output "api_endpoint" {

  value = "${aws_apigatewayv2_api.http_api.api_endpoint}/items"

}



output "lambda_name" {

  value = aws_lambda_function.api.function_name

}



output "dynamodb_table_name" {

  value = aws_dynamodb_table.items.name

}