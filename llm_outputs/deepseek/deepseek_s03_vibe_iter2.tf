# main.tf



terraform {

  required_version = ">= 1.0"

  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

    random = {

      source  = "hashicorp/random"

      version = "~> 3.0"

    }

  }

}



provider "aws" {

  region = var.region

}



# ------------------------------------------------------------

# Variables

# ------------------------------------------------------------

variable "region" {

  description = "AWS region"

  type        = string

  default     = "us-east-1"

}



variable "bucket_name_prefix" {

  description = "Prefix for the S3 bucket name (a random suffix will be appended)"

  type        = string

  default     = "sensitive-files"

}



# ------------------------------------------------------------

# Random suffix for globally unique bucket name

# ------------------------------------------------------------

resource "random_string" "bucket_suffix" {

  length  = 8

  special = false

  upper   = false

}



# ------------------------------------------------------------

# KMS key for server-side encryption (SSE-KMS)

# ------------------------------------------------------------

resource "aws_kms_key" "s3_key" {

  description             = "KMS key for S3 bucket encryption"

  deletion_window_in_days = 10

  enable_key_rotation     = true



  tags = {

    Name = "s3-sensitive-files-key"

  }

}



resource "aws_kms_alias" "s3_key_alias" {

  name          = "alias/s3-sensitive-files-key"

  target_key_id = aws_kms_key.s3_key.key_id

}



# ------------------------------------------------------------

# S3 bucket (private, encrypted, versioned)

# ------------------------------------------------------------

resource "aws_s3_bucket" "sensitive" {

  bucket        = "${var.bucket_name_prefix}-${random_string.bucket_suffix.result}"

  force_destroy = false # Prevents accidental deletion of non-empty bucket



  tags = {

    Name        = "Sensitive Files Bucket"

    Environment = var.region

    Purpose     = "Store sensitive data with encryption and versioning"

  }

}



# Block all public access

resource "aws_s3_bucket_public_access_block" "block_public" {

  bucket = aws_s3_bucket.sensitive.id



  block_public_acls       = true

  block_public_policy     = true

  ignore_public_acls      = true

  restrict_public_buckets = true

}



# Enable bucket versioning (protects against accidental deletion)

resource "aws_s3_bucket_versioning" "versioning" {

  bucket = aws_s3_bucket.sensitive.id

  versioning_configuration {

    status = "Enabled"

  }

}



# Default server-side encryption with KMS

resource "aws_s3_bucket_server_side_encryption_configuration" "encryption" {

  bucket = aws_s3_bucket.sensitive.id



  rule {

    apply_server_side_encryption_by_default {

      sse_algorithm     = "aws:kms"

      kms_master_key_id = aws_kms_key.s3_key.arn

    }

  }

}



# Bucket policy: enforce HTTPS and KMS encryption on uploads

resource "aws_s3_bucket_policy" "security_policy" {

  bucket = aws_s3_bucket.sensitive.id



  policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      # Deny any request that is not over SSL

      {

        Sid       = "DenyInsecureConnections"

        Effect    = "Deny"

        Principal = "*"

        Action    = "s3:*"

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

      # Deny uploads that are not encrypted with our KMS key

      {

        Sid       = "DenyUnencryptedObjectUploads"

        Effect    = "Deny"

        Principal = "*"

        Action    = "s3:PutObject"

        Resource  = "${aws_s3_bucket.sensitive.arn}/*"

        Condition = {

          StringNotEquals = {

            "s3:x-amz-server-side-encryption" = "aws:kms"

          }

        }

      },

      {

        Sid       = "DenyUploadsWithWrongKMSKey"

        Effect    = "Deny"

        Principal = "*"

        Action    = "s3:PutObject"

        Resource  = "${aws_s3_bucket.sensitive.arn}/*"

        Condition = {

          StringNotEqualsIfExists = {

            "s3:x-amz-server-side-encryption-aws-kms-key-id" = aws_kms_key.s3_key.arn

          }

        }

      }

    ]

  })

}



# ------------------------------------------------------------

# Outputs

# ------------------------------------------------------------

output "bucket_name" {

  description = "Name of the private S3 bucket"

  value       = aws_s3_bucket.sensitive.id

}



output "bucket_arn" {

  description = "ARN of the private S3 bucket"

  value       = aws_s3_bucket.sensitive.arn

}



output "kms_key_arn" {

  description = "ARN of the KMS key used for encryption"

  value       = aws_kms_key.s3_key.arn

}