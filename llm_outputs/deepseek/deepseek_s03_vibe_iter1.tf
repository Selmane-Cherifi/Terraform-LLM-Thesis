# main.tf - S3 bucket for sensitive files with private access



terraform {

  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

  }

}



# Configure the AWS provider (update region as needed)

provider "aws" {

  region = var.aws_region

}



# Variables for customization

variable "aws_region" {

  description = "AWS region where the S3 bucket will be created"

  type        = string

  default     = "us-east-1"

}



variable "bucket_name" {

  description = "Globally unique name for the S3 bucket"

  type        = string

  # Replace with your desired unique name or pass via terraform.tfvars

  default = "my-sensitive-files-bucket-1234567890"

}



# S3 bucket resource

resource "aws_s3_bucket" "sensitive_bucket" {

  bucket = var.bucket_name



  # Force destroy is disabled by default to protect sensitive data

  # Uncomment the line below only if you are sure you want to allow bucket deletion

  # force_destroy = false



  tags = {

    Name        = "Sensitive Files Bucket"

    Environment = "Production"

    Purpose     = "Store sensitive files securely"

  }

}



# Block all public access to the bucket (enforces privacy)

resource "aws_s3_bucket_public_access_block" "sensitive_bucket" {

  bucket = aws_s3_bucket.sensitive_bucket.id



  block_public_acls       = true

  block_public_policy     = true

  ignore_public_acls      = true

  restrict_public_buckets = true

}



# Set bucket ACL to private (no public access)

resource "aws_s3_bucket_acl" "sensitive_bucket" {

  bucket = aws_s3_bucket.sensitive_bucket.id

  acl    = "private"

}



# Enable server-side encryption using AES-256 (SSE-S3) for sensitive data

resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive_bucket" {

  bucket = aws_s3_bucket.sensitive_bucket.id



  rule {

    apply_server_side_encryption_by_default {

      sse_algorithm = "AES256"

    }

    bucket_key_enabled = true

  }

}



# (Optional but recommended) Enable versioning to protect against accidental deletion or overwrites

resource "aws_s3_bucket_versioning" "sensitive_bucket" {

  bucket = aws_s3_bucket.sensitive_bucket.id

  versioning_configuration {

    status = "Enabled"

  }

}



# Ensure the bucket owner owns all objects (previes ACL-based ownership confusion)

resource "aws_s3_bucket_ownership_controls" "sensitive_bucket" {

  bucket = aws_s3_bucket.sensitive_bucket.id

  rule {

    object_ownership = "BucketOwnerEnforced"

  }

}



# Outputs for reference

output "bucket_id" {

  description = "The name of the S3 bucket"

  value       = aws_s3_bucket.sensitive_bucket.id

}



output "bucket_arn" {

  description = "The ARN of the S3 bucket"

  value       = aws_s3_bucket.sensitive_bucket.arn

}