# 1. Provider Configuration

provider "aws" {

  region = "us-east-1" # Change to your preferred region

}



# 2. DynamoDB Table

resource "aws_dynamodb_table" "api_table" {

  name         = "serverless-api-data"

  billing_mode = "PAY_PER_REQUEST"

  hash_key     = "id"



  attribute {

    name = "id"

    type = "S"

  }



  tags = {

    Environment = "Dev"

    Project     = "ServerlessAPI"

  }

}



# 3. IAM Role and Policies for Lambda

resource "aws_iam_role" "lambda_role" {

  name = "serverless_api_lambda_role"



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



# IAM Policy for DynamoDB Access and CloudWatch Logs

resource "aws_iam_policy" "lambda_policy" {

  name        = "serverless_api_lambda_policy"

  description = "IAM policy for Lambda to interact with DynamoDB and CloudWatch"



  policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        Effect = "Allow"

        Action = [

          "dynamodb:PutItem",

          "dynamodb:GetItem",

          "dynamodb:UpdateItem",

          "dynamodb:DeleteItem",

          "dynamodb:Scan"

        ]

        Resource = aws_dynamodb_table.api_table.arn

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



resource "aws_iam_role_policy_attachment" "lambda_logs" {

  role       = aws_iam_role.lambda_role.name

  policy_arn = aws_iam_policy.lambda_policy.arn

}



# 4. Inline Lambda Function Code Packaging

data "archive_file" "lambda_zip" {

  type        = "zip"

  output_path = "${path.module}/lambda.zip"



  source {

    content  = <<EOF

import json

import boto3

import os



dynamodb = boto3.resource('dynamodb')

table = dynamodb.Table(os.environ['TABLE_NAME'])



def handler(event, context):

    http_method = event['requestContext']['http']['method']

    

    try:

        if http_method == 'POST':

            body = json.loads(event.get('body', '{}'))

            table.put_item(Item=body)

            return {

                'statusCode': 201,

                'body': json.dumps({'message': 'Item created successfully', 'item': body})

            }

            

        elif http_method == 'GET':

            query_params = event.get('queryStringParameters', {})

            item_id = query_params.get('id') if query_params else None

            

            if not item_id:

                return {'statusCode': 400, 'body': json.dumps({'error': 'Missing id parameter'})}

                

            response = table.get_item(Key={'id': item_id})

            if 'Item' in response:

                return {'statusCode': 200, 'body': json.dumps(response['Item'])}

            else:

                return {'statusCode': 404, 'body': json.dumps({'error': 'Item not found'})}

                

        return {

            'statusCode': 405,

            'body': json.dumps({'error': f'Method {http_method} not allowed'})

        }

    except Exception as e:

        return {

            'statusCode': 500,

            'body': json.dumps({'error': str(e)})

        }

EOF

    filename = "index.py"

  }

}



# 5. Lambda Function Resource

resource "aws_lambda_function" "api_handler" {

  filename         = data.archive_file.lambda_zip.output_path

  source_code_hash = data.archive_file.lambda_zip.output_base64sha256

  function_name    = "serverless-api-handler"

  role             = aws_iam_role.lambda_role.arn

  handler          = "index.handler"

  runtime          = "python3.11"



  environment {

    variables = {

      TABLE_NAME = aws_dynamodb_table.api_table.name

    }

  }

}



# 6. API Gateway (HTTP API v2)

resource "aws_apigatewayv2_api" "http_api" {

  name          = "serverless-http-api"

  protocol_type = "HTTP"

}



resource "aws_apigatewayv2_stage" "api_stage" {

  api_id      = aws_apigatewayv2_api.http_api.id

  name        = "$default"

  auto_deploy = true

}



# API Gateway Integration with Lambda

resource "aws_apigatewayv2_integration" "lambda_integration" {

  api_id           = aws_apigatewayv2_api.http_api.id

  integration_type = "AWS_PROXY"



  connection_type    = "INTERNET"

  description        = "Lambda integration"

  integration_method = "POST"

  integration_uri    = aws_lambda_function.api_handler.arn

}



# Catch-all Route ($default) to route all requests to our Lambda function

resource "aws_apigatewayv2_route" "api_route" {

  api_id    = aws_apigatewayv2_api.http_api.id

  route_key = "ANY /items"

  target    = "integrations/${aws_apigatewayv2_integration.lambda_integration.id}"

}



# 7. Lambda Permission for API Gateway Invocation

resource "aws_lambda_permission" "api_gw" {

  statement_id  = "AllowExecutionFromAPIGateway"

  action        = "lambda:InvokeFunction"

  function_name = aws_lambda_function.api_handler.function_name

  principal     = "apigateway.amazonaws.com"

  source_arn    = "${aws_apigatewayv2_api.http_api.execution_arn}/*/*"

}



# 8. Outputs

output "api_endpoint" {

  description = "The URL of the API Gateway endpoint"

  value       = "${aws_apigatewayv2_api.http_api.api_endpoint}/items"

}