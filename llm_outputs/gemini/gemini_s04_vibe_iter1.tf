terraform {

  required_version = ">= 1.0"

  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

    archive = {

      source  = "hashicorp/archive"

      version = "~> 2.0"

    }

  }

}



provider "aws" {

  region = "us-east-1" # Feel free to change this to your preferred region

}



# ==========================================

# 1. DynamoDB Table

# ==========================================

resource "aws_dynamodb_table" "api_table" {

  name         = "serverless-api-items"

  billing_mode = "PAY_PER_REQUEST"

  hash_key     = "id"



  attribute {

    name = "id"

    type = "S"

  }

}



# ==========================================

# 2. Lambda Function & Code Packaging

# ==========================================



# Inline Node.js code packaged into a ZIP file automatically

data "archive_file" "lambda_zip" {

  type        = "zip"

  output_path = "${path.module}/lambda.zip"



  source {

    filename = "index.mjs"

    content  = <<EOF

import { DynamoDBClient } from "@aws-sdk/client-dynamodb";

import { DynamoDBDocumentClient, PutCommand, ScanCommand } from "@aws-sdk/lib-dynamodb";



const client = new DynamoDBClient({});

const dynamo = DynamoDBDocumentClient.from(client);

const tableName = process.env.TABLE_NAME;



export const handler = async (event) => {

    let body;

    let statusCode = 200;

    const headers = { "Content-Type": "application/json" };



    try {

        switch (event.routeKey) {

            case "GET /items":

                const data = await dynamo.send(new ScanCommand({ TableName: tableName }));

                body = data.Items;

                break;

            case "POST /items":

                const requestJSON = JSON.parse(event.body);

                await dynamo.send(new PutCommand({

                    TableName: tableName,

                    Item: {

                        id: requestJSON.id,

                        name: requestJSON.name

                    }

                }));

                body = { message: `Item $\{requestJSON.id} successfully created.` };

                break;

            default:

                throw new Error(`Unsupported route: "$\{event.routeKey}"`);

        }

    } catch (err) {

        statusCode = 400;

        body = { error: err.message };

    } finally {

        body = JSON.stringify(body);

    }



    return { statusCode, body, headers };

};

EOF

  }

}



resource "aws_lambda_function" "api_lambda" {

  filename         = data.archive_file.lambda_zip.output_path

  function_name    = "serverless-api-handler"

  role             = aws_iam_role.lambda_role.arn

  handler          = "index.handler"

  source_code_hash = data.archive_file.lambda_zip.output_base64sha256

  runtime          = "nodejs20.x"



  environment {

    variables = {

      TABLE_NAME = aws_dynamodb_table.api_table.name

    }

  }

}



# ==========================================

# 3. IAM Roles & Permissions

# ==========================================

resource "aws_iam_role" "lambda_role" {

  name = "serverless-api-lambda-role"



  assume_role_policy = jsonencode({

    Version = "2012-10-17"

    Statement = [{

      Action    = "sts:AssumeRole"

      Effect    = "Allow"

      Principal = { Service = "lambda.amazonaws.com" }

    }]

  })

}



resource "aws_iam_policy" "lambda_policy" {

  name = "serverless-api-lambda-policy"



  policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        Effect = "Allow"

        Action = [

          "dynamodb:PutItem",

          "dynamodb:Scan",

          "dynamodb:GetItem"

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



# ==========================================

# 4. API Gateway (HTTP API)

# ==========================================

resource "aws_apigatewayv2_api" "http_api" {

  name          = "serverless-http-api"

  protocol_type = "HTTP"

}



resource "aws_apigatewayv2_stage" "default" {

  api_id      = aws_apigatewayv2_api.http_api.id

  name        = "$default"

  auto_deploy = true

}



resource "aws_apigatewayv2_integration" "lambda_integration" {

  api_id                 = aws_apigatewayv2_api.http_api.id

  integration_type       = "AWS_PROXY"

  integration_uri        = aws_lambda_function.api_lambda.arn

  integration_method     = "POST"

  payload_format_version = "2.0"

}



# Routes mapping to our single Lambda

resource "aws_apigatewayv2_route" "get_items" {

  api_id    = aws_apigatewayv2_api.http_api.id

  route_key = "GET /items"

  target    = "integrations/${aws_apigatewayv2_integration.lambda_integration.id}"

}



resource "aws_apigatewayv2_route" "post_items" {

  api_id    = aws_apigatewayv2_api.http_api.id

  route_key = "POST /items"

  target    = "integrations/${aws_apigatewayv2_integration.lambda_integration.id}"

}



# Permission for API Gateway to invoke the Lambda

resource "aws_lambda_permission" "api_gw" {

  statement_id  = "AllowExecutionFromAPIGateway"

  action        = "lambda:InvokeFunction"

  function_name = aws_lambda_function.api_lambda.function_name

  principal     = "apigateway.amazonaws.com"

  source_arn    = "${aws_apigatewayv2_api.http_api.execution_arn}/*/*"

}



# ==========================================

# 5. Outputs

# ==========================================

output "api_endpoint" {

  value       = "${aws_apigatewayv2_stage.default.invoke_url}items"

  description = "The HTTP API base endpoint URL for items"

}