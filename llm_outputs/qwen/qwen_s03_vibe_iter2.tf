terraform {

  required_version = ">= 1.0"

  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0" # Compatible with AWS Provider 5.x and 6.x

    }

  }

}



provider "aws" {

  # Replace with your target region

  region = "us-east-1" 

}



# ------------------------------------------------------------------------------

# Variables

# ------------------------------------------------------------------------------

variable "bucket_name" {

  description = "The name of the S3 bucket. Must be globally unique across all of AWS."

  type        = string

  default     = "my-org-sensitive-data-bucket-2026"

}



variable "environment" {

  description = "Environment tag (e.g., dev, staging, prod)"

  type        = string

  default     = "prod"

}



# ------------------------------------------------------------------------------

# KMS Key for Encryption at Rest

# ------------------------------------------------------------------------------

resource "aws_kms_key" "sensitive_data_key" {

  description             = "KMS key for encrypting sensitive S3 bucket data"

  deletion_window_in_days = 7

  enable_key_rotation     = true # Best practice for sensitive data



  tags = {

    Name        = "${var.bucket_name}-kms-key"

    Environment = var.environment

    DataClass   = "Sensitive"

  }

}



resource "aws_kms_alias" "sensitive_data_key_alias" {

  name          = "alias/${var.bucket_name}-kms-key"

  target_key_id = aws_kms_key.sensitive_data_key.key_id

}



# ------------------------------------------------------------------------------

# S3 Bucket Resources

# ------------------------------------------------------------------------------

resource "aws_s3_bucket" "sensitive_bucket" {

  bucket = var.bucket_name



  tags = {

    Name        = var.bucket_name

    Environment = var.environment

    DataClass   = "Sensitive"

  }

}



# 1. Disable ACLs and enforce bucket owner controls (AWS Best Practice)

resource "aws_s3_bucket_ownership_controls" "sensitive_bucket_ownership" {

  bucket = aws_s3_bucket.sensitive_bucket.id



  rule {

    object_ownership = "BucketOwnerEnforced"

  }

}



# 2. Block ALL public access to ensure the bucket remains strictly private

resource "aws_s3_bucket_public_access_block" "sensitive_bucket_pab" {

  bucket = aws_s3_bucket.sensitive_bucket.id



  block_public_acls       = true

  block_public_policy     = true

  ignore_public_acls      = true

  restrict_public_buckets = true

}



# 3. Enable versioning to protect against accidental deletion/overwrites

resource "aws_s3_bucket_versioning" "sensitive_bucket_versioning" {

  bucket = aws_s3_bucket.sensitive_bucket.id



  versioning_configuration {

    status = "Enabled"

  }

}



# 4. Enforce Server-Side Encryption using the dedicated KMS Key

resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive_bucket_encryption" {

  bucket = aws_s3_bucket.sensitive_bucket.id



  rule {

    apply_server_side_encryption_by_default {

      sse_algorithm     = "aws:kms"

      kms_master_key_id = aws_kms_key.sensitive_data_key.arn

    }

    # Bucket Key reduces the number of KMS API calls, lowering costs and improving performance

    bucket_key_enabled = true 

  }

}



# ------------------------------------------------------------------------------

# Outputs

# ------------------------------------------------------------------------------

output "bucket_name" {

  description = "The name of the created S3 bucket"

  value       = aws_s3_bucket.sensitive_bucket.bucket

}



output "bucket_arn" {

  description = "The ARN of the created S3 bucket"

  value       = aws_s3_bucket.sensitive_bucket.arn

}



output "kms_key_arn" {

  description = "The ARN of the KMS key used for bucket encryption"

  value       = aws_kms_key.sensitive_data_key.arn

}