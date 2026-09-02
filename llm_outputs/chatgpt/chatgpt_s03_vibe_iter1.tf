terraform {

  required_version = ">= 1.5.0"



  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

  }

}



provider "aws" {

  region = var.aws_region

}



variable "aws_region" {

  description = "AWS region where the bucket will be created."

  type        = string

  default     = "us-east-1"

}



variable "bucket_name" {

  description = "Globally unique S3 bucket name."

  type        = string

}



resource "aws_s3_bucket" "sensitive_files" {

  bucket = var.bucket_name



  tags = {

    Name        = var.bucket_name

    Purpose     = "Sensitive files storage"

    Environment = "private"

  }

}



resource "aws_s3_bucket_public_access_block" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  block_public_acls       = true

  block_public_policy     = true

  ignore_public_acls      = true

  restrict_public_buckets = true

}



resource "aws_s3_bucket_ownership_controls" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  rule {

    object_ownership = "BucketOwnerEnforced"

  }

}



resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  rule {

    apply_server_side_encryption_by_default {

      sse_algorithm = "AES256"

    }



    bucket_key_enabled = true

  }

}



resource "aws_s3_bucket_versioning" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  versioning_configuration {

    status = "Enabled"

  }

}



resource "aws_s3_bucket_policy" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        Sid      = "DenyInsecureTransport"

        Effect   = "Deny"

        Principal = "*"

        Action   = "s3:*"

        Resource = [

          aws_s3_bucket.sensitive_files.arn,

          "${aws_s3_bucket.sensitive_files.arn}/*"

        ]

        Condition = {

          Bool = {

            "aws:SecureTransport" = "false"

          }

        }

      }

    ]

  })

}