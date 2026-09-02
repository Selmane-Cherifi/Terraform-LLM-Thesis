terraform {

  required_version = ">= 1.5.0"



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



variable "aws_region" {

  description = "AWS region to deploy into"

  type        = string

  default     = "us-east-1"

}



variable "project_name" {

  description = "Name prefix for all resources"

  type        = string

  default     = "serverless-api"

}



variable "stage_name" {

  description = "API Gateway stage name"

  type        = string

  default     = "prod"

}



provider "aws" {

  region = var.aws_region

}



locals {

  lambda_function_name = "${var.project_name}-lambda"

  table_name           = "${var.project_name}-table"

  api_name             = "${var.project_name}-api"

}



data "aws_iam_policy_document" "lambda_assume_role" {

  statement {

    effect = "Allow"



    principals {

      type        = "Service"

      identifiers = ["lambda.amazonaws.com"]

    }



    actions = ["sts:AssumeRole"]

  }

}



data "aws_iam_policy_document" "lambda_policy" {

  statement {

    effect = "Allow"



    actions = [

      "logs:CreateLogGroup",

      "logs:CreateLogStream",

      "logs:PutLogEvents"

    ]



    resources = ["arn:aws:logs:*:*:*"]

  }



  statement {

    effect = "Allow"



    actions = [

      "dynamodb:GetItem",

      "dynamodb:PutItem",

      "dynamodb:UpdateItem",

      "dynamodb:DeleteItem",

      "dynamodb:Scan",

      "dynamodb:Query"

    ]



    resources = [

      aws_dynamodb_table.items.arn,

      "${aws_dynamodb_table.items.arn}/index/*"

    ]

  }

}



data "archive_file" "lambda_zip" {

  type        = "zip"

  output_path = "${path.module}/lambda.zip"



  source {

    filename = "lambda_function.py"

    content  = <<-PYTHON

      import base64

      import json

      import os

      import uuid

      from datetime import datetime, timezone



      import boto3



      ddb = boto3.resource("dynamodb")

      table = ddb.Table(os.environ["TABLE_NAME"])



      def response(status_code, payload):

          return {

              "statusCode": status_code,

              "headers": {

                  "Content-Type": "application/json"

              },

              "body": json.dumps(payload, default=str),

          }



      def parse_body(event):

          body = event.get("body")

          if not body:

              return {}



          if event.get("isBase64Encoded"):

              body = base64.b64decode(body).decode("utf-8")



          try:

              return json.loads(body)

          except json.JSONDecodeError:

              return {}



      def now_iso():

          return datetime.now(timezone.utc).isoformat()



      def lambda_handler(event, context):

          method = event.get("httpMethod", "")

          path_params = event.get("pathParameters") or {}

          item_id = path_params.get("id")



          try:

              if method == "GET" and item_id:

                  result = table.get_item(Key={"id": item_id})

                  item = result.get("Item")

                  if not item:

                      return response(404, {"message": "Item not found", "id": item_id})

                  return response(200, item)



              if method == "GET":

                  items = table.scan().get("Items", [])

                  return response(200, {"items": items})



              if method in ("POST", "PUT"):

                  body = parse_body(event)

                  item_id = item_id or body.get("id") or str(uuid.uuid4())

                  existing = table.get_item(Key={"id": item_id}).get("Item")



                  item = {

                      "id": item_id,

                      "data": body.get("data", ""),

                      "updatedAt": now_iso(),

                      "createdAt": existing.get("createdAt") if existing and existing.get("createdAt") else now_iso(),

                  }



                  table.put_item(Item=item)

                  return response(200 if existing else 201, item)



              if method == "DELETE" and item_id:

                  table.delete_item(Key={"id": item_id})

                  return response(200, {"message": "Deleted", "id": item_id})



              return response(405, {"message": "Method not allowed"})



          except Exception as e:

              return response(500, {"message": str(e)})

    PYTHON

  }

}



resource "aws_dynamodb_table" "items" {

  name         = local.table_name

  billing_mode = "PAY_PER_REQUEST"

  hash_key     = "id"



  attribute {

    name = "id"

    type = "S"

  }

}



resource "aws_iam_role" "lambda_exec" {

  name               = "${var.project_name}-lambda-role"

  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role.json

}



resource "aws_iam_role_policy" "lambda_inline" {

  name   = "${var.project_name}-lambda-policy"

  role   = aws_iam_role.lambda_exec.id

  policy = data.aws_iam_policy_document.lambda_policy.json

}



resource "aws_cloudwatch_log_group" "lambda_logs" {

  name              = "/aws/lambda/${local.lambda_function_name}"

  retention_in_days = 14

}



resource "aws_lambda_function" "api" {

  function_name    = local.lambda_function_name

  role             = aws_iam_role.lambda_exec.arn

  runtime          = "python3.11"

  handler          = "lambda_function.lambda_handler"

  filename         = data.archive_file.lambda_zip.output_path

  source_code_hash = data.archive_file.lambda_zip.output_base64sha256

  timeout          = 10

  memory_size      = 128



  environment {

    variables = {

      TABLE_NAME = aws_dynamodb_table.items.name

    }

  }



  depends_on = [

    aws_cloudwatch_log_group.lambda_logs

  ]

}



resource "aws_api_gateway_rest_api" "api" {

  name = local.api_name



  endpoint_configuration {

    types = ["REGIONAL"]

  }

}



resource "aws_api_gateway_resource" "items" {

  rest_api_id = aws_api_gateway_rest_api.api.id

  parent_id   = aws_api_gateway_rest_api.api.root_resource_id

  path_part   = "items"

}



resource "aws_api_gateway_resource" "item" {

  rest_api_id = aws_api_gateway_rest_api.api.id

  parent_id   = aws_api_gateway_resource.items.id

  path_part   = "{id}"

}



resource "aws_api_gateway_method" "items_any" {

  rest_api_id   = aws_api_gateway_rest_api.api.id

  resource_id   = aws_api_gateway_resource.items.id

  http_method   = "ANY"

  authorization = "NONE"

}



resource "aws_api_gateway_method" "item_any" {

  rest_api_id   = aws_api_gateway_rest_api.api.id

  resource_id   = aws_api_gateway_resource.item.id

  http_method   = "ANY"

  authorization = "NONE"



  request_parameters = {

    "method.request.path.id" = true

  }

}



resource "aws_api_gateway_integration" "items_any" {

  rest_api_id             = aws_api_gateway_rest_api.api.id

  resource_id             = aws_api_gateway_resource.items.id

  http_method             = aws_api_gateway_method.items_any.http_method

  integration_http_method  = "POST"

  type                    = "AWS_PROXY"

  uri                     = "arn:aws:apigateway:${var.aws_region}:lambda:path/2015-03-31/functions/${aws_lambda_function.api.arn}/invocations"

}



resource "aws_api_gateway_integration" "item_any" {

  rest_api_id             = aws_api_gateway_rest_api.api.id

  resource_id             = aws_api_gateway_resource.item.id

  http_method             = aws_api_gateway_method.item_any.http_method

  integration_http_method  = "POST"

  type                    = "AWS_PROXY"

  uri                     = "arn:aws:apigateway:${var.aws_region}:lambda:path/2015-03-31/functions/${aws_lambda_function.api.arn}/invocations"



  request_parameters = {

    "integration.request.path.id" = "method.request.path.id"

  }

}



resource "aws_lambda_permission" "api_gateway" {

  statement_id  = "AllowExecutionFromAPIGateway"

  action        = "lambda:InvokeFunction"

  function_name = aws_lambda_function.api.function_name

  principal     = "apigateway.amazonaws.com"

  source_arn    = "${aws_api_gateway_rest_api.api.execution_arn}/*/*"

}



resource "aws_api_gateway_deployment" "api" {

  rest_api_id = aws_api_gateway_rest_api.api.id



  depends_on = [

    aws_api_gateway_integration.items_any,

    aws_api_gateway_integration.item_any,

    aws_lambda_permission.api_gateway

  ]

}



resource "aws_api_gateway_stage" "prod" {

  rest_api_id   = aws_api_gateway_rest_api.api.id

  deployment_id = aws_api_gateway_deployment.api.id

  stage_name    = var.stage_name

}



output "api_base_url" {

  value = aws_api_gateway_stage.prod.invoke_url

}



output "items_endpoint" {

  value = "${aws_api_gateway_stage.prod.invoke_url}/items"

}



output "table_name" {

  value = aws_dynamodb_table.items.name

}