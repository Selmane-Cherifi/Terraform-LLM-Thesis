terraform {

  required_version = ">= 1.5.0"



  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

  }

}



variable "aws_region" {

  type        = string

  description = "AWS region to deploy resources into."

  default     = "us-east-1"

}



variable "bucket_name" {

  type        = string

  description = "Globally unique S3 bucket name."

}



provider "aws" {

  region = var.aws_region

}



resource "aws_kms_key" "s3" {

  description             = "KMS key for encrypting sensitive files in S3"

  deletion_window_in_days = 7

  enable_key_rotation     = true

}



resource "aws_kms_alias" "s3" {

  name          = "alias/s3-sensitive-files"

  target_key_id = aws_kms_key.s3.key_id

}



resource "aws_s3_bucket" "sensitive" {

  bucket = var.bucket_name



  tags = {

    Name        = var.bucket_name

    Purpose     = "Sensitive file storage"

    Environment = "private"

  }

}



resource "aws_s3_bucket_public_access_block" "sensitive" {

  bucket = aws_s3_bucket.sensitive.id



  block_public_acls       = true

  block_public_policy     = true

  ignore_public_acls      = true

  restrict_public_buckets = true

}



resource "aws_s3_bucket_ownership_controls" "sensitive" {

  bucket = aws_s3_bucket.sensitive.id



  rule {

    object_ownership = "BucketOwnerEnforced"

  }

}



resource "aws_s3_bucket_versioning" "sensitive" {

  bucket = aws_s3_bucket.sensitive.id



  versioning_configuration {

    status = "Enabled"

  }

}



resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive" {

  bucket = aws_s3_bucket.sensitive.id



  rule {

    apply_server_side_encryption_by_default {

      kms_master_key_id = aws_kms_key.s3.arn

      sse_algorithm     = "aws:kms"

    }



    bucket_key_enabled = true

  }

}



resource "aws_s3_bucket_policy" "sensitive" {

  bucket = aws_s3_bucket.sensitive.id



  policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        Sid      = "DenyInsecureTransport"

        Effect   = "Deny"

        Principal = "*"

        Action   = "s3:*"

        Resource = [

          aws_s3_bucket.sensitive.arn,

          "${aws_s3_bucket.sensitive.arn}/*"

        ]

        Condition = {

          Bool = {

            "aws:SecureTransport" = "false"

          }

        }

      },

      {

        Sid      = "DenyUnencryptedObjectUploads"

        Effect   = "Deny"

        Principal = "*"

        Action   = "s3:PutObject"

        Resource = "${aws_s3_bucket.sensitive.arn}/*"

        Condition = {

          StringNotEqualsIfExists = {

            "s3:x-amz-server-side-encryption" = "aws:kms"

          }

        }

      },

      {

        Sid      = "DenyWrongEncryptionKey"

        Effect   = "Deny"

        Principal = "*"

        Action   = "s3:PutObject"

        Resource = "${aws_s3_bucket.sensitive.arn}/*"

        Condition = {

          StringNotEqualsIfExists = {

            "s3:x-amz-server-side-encryption-aws-kms-key-id" = aws_kms_key.s3.arn

          }

        }

      }

    ]

  })

}