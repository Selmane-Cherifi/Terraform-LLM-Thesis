terraform {

  required_version = ">= 1.5.0"



  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = ">= 6.0"

    }

    archive = {

      source  = "hashicorp/archive"

      version = ">= 2.0"

    }

  }

}



provider "aws" {

  region = var.aws_region

}



variable "aws_region" {

  description = "AWS region to deploy into."

  type        = string

  default     = "us-east-1"

}



variable "project_name" {

  description = "Base name used for all resources."

  type        = string

  default     = "serverless-api"

}



data "aws_region" "current" {}



data "aws_caller_identity" "current" {}



data "archive_file" "lambda_zip" {

  type        = "zip"

  output_path = "${path.module}/lambda.zip"



  source {

    filename = "lambda_function.py"

    content  = <<-PY

      import json

      import os



      import boto3

      from boto3.dynamodb.types import TypeDeserializer, TypeSerializer



      dynamodb = boto3.resource("dynamodb")

      table = dynamodb.Table(os.environ["TABLE_NAME"])



      serializer = TypeSerializer()

      deserializer = TypeDeserializer()



      def _response(status_code, body):

          return {

              "statusCode": status_code,

              "headers": {

                  "Content-Type": "application/json"

              },

              "body": json.dumps(body, default=str),

          }



      def _to_python(item):

          return {k: deserializer.deserialize(v) for k, v in item.items()}



      def _to_dynamodb(item):

          return {k: serializer.serialize(v) for k, v in item.items()}



      def lambda_handler(event, context):

          method = event.get("httpMethod", "")

          query = event.get("queryStringParameters") or {}



          if method == "GET":

              item_id = query.get("id")



              if item_id:

                  result = table.get_item(Key={"id": item_id})

                  item = result.get("Item")

                  if not item:

                      return _response(404, {"message": "Item not found"})

                  return _response(200, _to_python(item))



              result = table.scan()

              items = [_to_python(item) for item in result.get("Items", [])]

              return _response(200, items)



          if method in ("POST", "PUT"):

              raw_body = event.get("body") or "{}"

              if event.get("isBase64Encoded"):

                  return _response(400, {"message": "Base64-encoded bodies are not supported in this example"})



              try:

                  body = json.loads(raw_body)

              except json.JSONDecodeError:

                  return _response(400, {"message": "Request body must be valid JSON"})



              if "id" not in body:

                  return _response(400, {"message": "Field 'id' is required"})



              # Write/update the whole item.

              table.put_item(Item=body)

              return _response(200, body)



          return _response(405, {"message": "Method not allowed"})

    PY

  }

}



resource "aws_dynamodb_table" "items" {

  name         = "${var.project_name}-items"

  billing_mode = "PAY_PER_REQUEST"

  hash_key     = "id"



  attribute {

    name = "id"

    type = "S"

  }

}



resource "aws_iam_role" "lambda_exec" {

  name = "${var.project_name}-lambda-exec"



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



resource "aws_iam_role_policy_attachment" "lambda_basic" {

  role       = aws_iam_role.lambda_exec.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"

}



resource "aws_iam_role_policy" "lambda_dynamodb" {

  name = "${var.project_name}-lambda-dynamodb"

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

          "dynamodb:Scan"

        ]

        Resource = aws_dynamodb_table.items.arn

      }

    ]

  })

}



resource "aws_lambda_function" "api" {

  function_name = "${var.project_name}-api"

  role          = aws_iam_role.lambda_exec.arn

  handler       = "lambda_function.lambda_handler"

  runtime       = "python3.12"

  timeout       = 10



  filename         = data.archive_file.lambda_zip.output_path

  source_code_hash = data.archive_file.lambda_zip.output_base64sha256



  environment {

    variables = {

      TABLE_NAME = aws_dynamodb_table.items.name

    }

  }



  depends_on = [

    aws_iam_role_policy_attachment.lambda_basic,

    aws_iam_role_policy.lambda_dynamodb

  ]

}



resource "aws_api_gateway_rest_api" "api" {

  name        = "${var.project_name}-rest-api"

  description = "Serverless API backed by Lambda and DynamoDB"

}



resource "aws_api_gateway_resource" "items" {

  rest_api_id = aws_api_gateway_rest_api.api.id

  parent_id   = aws_api_gateway_rest_api.api.root_resource_id

  path_part   = "items"

}



resource "aws_api_gateway_method" "items" {

  rest_api_id   = aws_api_gateway_rest_api.api.id

  resource_id   = aws_api_gateway_resource.items.id

  http_method   = "ANY"

  authorization = "NONE"

}



resource "aws_api_gateway_integration" "items" {

  rest_api_id             = aws_api_gateway_rest_api.api.id

  resource_id             = aws_api_gateway_resource.items.id

  http_method             = aws_api_gateway_method.items.http_method

  integration_http_method  = "POST"

  type                    = "AWS_PROXY"

  uri                     = "arn:aws:apigateway:${data.aws_region.current.name}:lambda:path/2015-03-31/functions/${aws_lambda_function.api.arn}/invocations"

}



resource "aws_lambda_permission" "allow_apigw" {

  statement_id  = "AllowAPIGatewayInvoke"

  action        = "lambda:InvokeFunction"

  function_name = aws_lambda_function.api.function_name

  principal     = "apigateway.amazonaws.com"

  source_arn    = "${aws_api_gateway_rest_api.api.execution_arn}/*/*/*"

}



resource "aws_api_gateway_deployment" "api" {

  rest_api_id = aws_api_gateway_rest_api.api.id



  triggers = {

    redeployment = sha1(jsonencode([

      aws_api_gateway_resource.items.id,

      aws_api_gateway_method.items.id,

      aws_api_gateway_integration.items.id,

      aws_lambda_function.api.source_code_hash

    ]))

  }



  depends_on = [

    aws_lambda_permission.allow_apigw,

    aws_api_gateway_integration.items

  ]

}



resource "aws_api_gateway_stage" "prod" {

  rest_api_id   = aws_api_gateway_rest_api.api.id

  deployment_id = aws_api_gateway_deployment.api.id

  stage_name    = "prod"

}



output "api_url" {

  value = "https://${aws_api_gateway_rest_api.api.id}.execute-api.${data.aws_region.current.name}.amazonaws.com/${aws_api_gateway_stage.prod.stage_name}/items"

}



output "dynamodb_table_name" {

  value = aws_dynamodb_table.items.name

}