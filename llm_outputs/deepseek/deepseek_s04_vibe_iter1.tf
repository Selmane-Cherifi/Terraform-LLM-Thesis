terraform {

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

  region = var.region

}



variable "region" {

  description = "AWS region"

  default     = "us-east-1"

}



# ---------- Lambda source code (inline) ----------

resource "local_file" "lambda_py" {

  filename = "${path.module}/index.py"

  content  = <<EOF

import json, os, boto3



dynamodb = boto3.resource('dynamodb')

table = dynamodb.Table(os.environ['TABLE_NAME'])



def lambda_handler(event, context):

    method = event['requestContext']['http']['method']

    path_params = event.get('pathParameters') or {}



    if method == 'POST':

        body = json.loads(event['body'])

        item = {'id': body['id'], 'data': body.get('data', '')}

        table.put_item(Item=item)

        return {'statusCode': 201, 'body': json.dumps({'message': 'Item created'})}



    elif method == 'GET':

        item_id = path_params.get('id')

        if item_id:

            resp = table.get_item(Key={'id': item_id})

            item = resp.get('Item')

            if item:

                return {'statusCode': 200, 'body': json.dumps(item)}

            return {'statusCode': 404, 'body': json.dumps({'message': 'Not found'})}

        else:

            resp = table.scan()

            return {'statusCode': 200, 'body': json.dumps(resp.get('Items', []))}



    else:

        return {'statusCode': 400, 'body': json.dumps({'message': 'Unsupported method'})}

EOF

}



data "archive_file" "lambda_zip" {

  type        = "zip"

  source_file = local_file.lambda_py.filename

  output_path = "${path.module}/lambda.zip"

  depends_on  = [local_file.lambda_py]

}



# ---------- DynamoDB ----------

resource "aws_dynamodb_table" "items" {

  name         = "items"

  billing_mode = "PAY_PER_REQUEST"

  hash_key     = "id"



  attribute {

    name = "id"

    type = "S"

  }

}



# ---------- IAM ----------

data "aws_iam_policy_document" "lambda_assume_role" {

  statement {

    effect  = "Allow"

    actions = ["sts:AssumeRole"]

    principals {

      type        = "Service"

      identifiers = ["lambda.amazonaws.com"]

    }

  }

}



resource "aws_iam_role" "lambda_exec" {

  name               = "api-lambda-role"

  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role.json

}



resource "aws_iam_role_policy_attachment" "lambda_basic_execution" {

  role       = aws_iam_role.lambda_exec.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"

}



resource "aws_iam_policy" "dynamodb_access" {

  name = "DynamoDBAccessForLambdaAPI"

  policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        Effect = "Allow"

        Action = [

          "dynamodb:GetItem",

          "dynamodb:PutItem",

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



# ---------- Lambda function ----------

resource "aws_lambda_function" "api" {

  filename         = data.archive_file.lambda_zip.output_path

  function_name    = "serverless-api"

  role             = aws_iam_role.lambda_exec.arn

  handler          = "index.lambda_handler"

  source_code_hash = data.archive_file.lambda_zip.output_base64sha256

  runtime          = "python3.9"



  environment {

    variables = {

      TABLE_NAME = aws_dynamodb_table.items.name

    }

  }



  depends_on = [

    aws_iam_role_policy_attachment.lambda_basic_execution,

    aws_iam_role_policy_attachment.lambda_dynamodb

  ]

}



# ---------- API Gateway (HTTP API) ----------

resource "aws_apigatewayv2_api" "http_api" {

  name          = "serverless-api"

  protocol_type = "HTTP"

}



resource "aws_apigatewayv2_stage" "default" {

  api_id      = aws_apigatewayv2_api.http_api.id

  name        = "$default"

  auto_deploy = true

}



resource "aws_apigatewayv2_integration" "lambda" {

  api_id                 = aws_apigatewayv2_api.http_api.id

  integration_type       = "AWS_PROXY"

  integration_uri        = aws_lambda_function.api.invoke_arn

  payload_format_version = "2.0"

}



resource "aws_apigatewayv2_route" "proxy" {

  api_id    = aws_apigatewayv2_api.http_api.id

  route_key = "ANY /{proxy+}"

  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"

}



resource "aws_lambda_permission" "api_gateway" {

  statement_id  = "AllowAPIGatewayInvoke"

  action        = "lambda:InvokeFunction"

  function_name = aws_lambda_function.api.function_name

  principal     = "apigateway.amazonaws.com"

  source_arn    = "${aws_apigatewayv2_api.http_api.execution_arn}/*/*/{proxy+}"

}



# ---------- Output ----------

output "api_endpoint" {

  description = "Base URL of the serverless API"

  value       = aws_apigatewayv2_stage.default.invoke_url

}