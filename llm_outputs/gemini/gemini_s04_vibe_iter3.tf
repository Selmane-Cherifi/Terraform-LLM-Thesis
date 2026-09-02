# 1. Provider Configuration

provider "aws" {

  region = "us-east-1" # Change to your preferred region

}



# 2. DynamoDB Table

resource "aws_dynamodb_table" "api_table" {

  name         = "ServerlessApiTable"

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



# Attach basic execution policy for CloudWatch Logging

resource "aws_iam_role_policy_attachment" "lambda_logs" {

  role       = aws_iam_role.lambda_role.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"

}



# Custom Policy for DynamoDB Read/Write access

resource "aws_iam_policy" "lambda_dynamodb_policy" {

  name        = "lambda_dynamodb_policy"

  description = "Allows Lambda to read and write to the specific DynamoDB table"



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

        Resource = aws_dynamodb_table.api_table.arn

      }

    ]

  })

}



resource "aws_iam_role_policy_attachment" "lambda_dynamodb" {

  role       = aws_iam_role.lambda_role.name

  policy_arn = aws_iam_policy.lambda_dynamodb_policy.arn

}



# 4. Lambda Function

# Inline dummy code for the Lambda function

data "archive_file" "lambda_zip" {

  type        = "zip"

  output_path = "${path.module}/lambda.zip"



  source {

    content  = <<EOF

exports.handler = async (event) => {

    console.log("Event: ", JSON.stringify(event, null, 2));

    

    // Simple routing example based on HTTP method

    const httpMethod = event.requestContext.http.method;

    

    return {

        statusCode: 200,

        headers: { "Content-Type": "application/json" },

        body: JSON.stringify({

            message: `Hello from Lambda! You executed a $${httpMethod} request.`,

            table: "ServerlessApiTable"

        }),

    };

};

EOF

    filename = "index.js"

  }

}



resource "aws_lambda_function" "api_lambda" {

  filename         = data.archive_file.lambda_zip.output_path

  function_name    = "ServerlessApiHandler"

  role             = aws_iam_role.lambda_role.arn

  handler          = "index.handler"

  source_code_hash = data.archive_file.lambda_zip.output_base64sha256

  runtime          = "nodejs18.x"



  environment {

    variables = {

      DYNAMODB_TABLE = aws_dynamodb_table.api_table.name

    }

  }

}



# CloudWatch Log Group for Lambda

resource "aws_cloudwatch_log_group" "lambda_log_group" {

  name              = "/aws/lambda/${aws_lambda_function.api_lambda.function_name}"

  retention_in_days = 7

}



# 5. API Gateway (HTTP API)

resource "aws_apigatewayv2_api" "http_api" {

  name          = "serverless-http-api"

  protocol_type = "HTTP"

}



resource "aws_apigatewayv2_stage" "api_stage" {

  api_id      = aws_apigatewayv2_api.http_api.id

  name        = "$default"

  auto_deploy = true

}



# Integration between API Gateway and Lambda

resource "aws_apigatewayv2_integration" "lambda_integration" {

  api_id           = aws_apigatewayv2_api.http_api.id

  integration_type = "AWS_PROXY"



  integration_uri    = aws_lambda_function.api_lambda.arn

  integration_method = "POST"

}



# Route that routes ALL requests to the Lambda function

resource "aws_apigatewayv2_route" "api_route" {

  api_id    = aws_apigatewayv2_api.http_api.id

  route_key = "ANY /{proxy+}"

  target    = "integrations/${aws_apigatewayv2_integration.lambda_integration.id}"

}



# Permission for API Gateway to invoke the Lambda function

resource "aws_lambda_permission" "api_gw_permission" {

  statement_id  = "AllowExecutionFromAPIGateway"

  action        = "lambda:InvokeFunction"

  function_name = aws_lambda_function.api_lambda.function_name

  principal     = "apigateway.amazonaws.com"

  source_arn    = "${aws_apigatewayv2_api.http_api.execution_arn}/*/*"

}



# 6. Outputs

output "api_endpoint" {

  value       = "${aws_apigatewayv2_stage.api_stage.invoke_url}/items"

  description = "The URL to invoke your serverless API endpoint"

}