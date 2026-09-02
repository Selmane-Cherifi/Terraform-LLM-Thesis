# main.tf



# 1. Specify the Required Providers and Version

terraform {

  required_version = ">= 1.0.0"

  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

  }

}



# 2. Configure the AWS Provider

provider "aws" {

  region = "us-east-1" # Change to your preferred region

}



# 3. Create the S3 Bucket

resource "aws_s3_bucket" "sensitive_data" {

  # Replace with a unique bucket name; S3 bucket names must be globally unique

  bucket        = "my-highly-sensitive-data-bucket-2026" 

  force_destroy = false # Prevents accidental deletion of the bucket if it contains objects



  tags = {

    Name        = "Sensitive Data Storage"

    Environment = "Production"

    ManagedBy   = "Terraform"

  }

}



# 4. Enforce Bucket Ownership Controls

# Ensures that the bucket owner owns all uploaded objects

resource "aws_s3_bucket_ownership_controls" "sensitive_data_oc" {

  bucket = aws_s3_bucket.sensitive_data.id

  rule {

    object_ownership = "BucketOwnerEnforced"

  }

}



# 5. Disable Public Access (Crucial for Privacy)

# This acts as a master switch to block all public ACLs and policies

resource "aws_s3_bucket_public_access_block" "sensitive_data_public_block" {

  bucket = aws_s3_bucket.sensitive_data.id



  block_public_acls       = true

  block_public_policy     = true

  ignore_public_acls      = true

  restrict_public_buckets = true

}



# 6. Enable Server-Side Encryption (SSE-S3)

# Automatically encrypts files when they are written to the bucket

resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive_data_encryption" {

  bucket = aws_s3_bucket.sensitive_data.id



  rule {

    apply_server_side_encryption_by_default {

      sse_algorithm = "AES256"

    }

  }

}



# 7. Enable Versioning (Optional but highly recommended for sensitive files)

# Keeps a history of your files to protect against accidental deletion or overwrites

resource "aws_s3_bucket_versioning" "sensitive_data_versioning" {

  bucket = aws_s3_bucket.sensitive_data.id

  versioning_configuration {

    status = "Enabled"

  }

}



# 8. Bucket Policy to Enforce HTTPS/SSL Only

# Rejects any unencrypted connections (HTTP) attempting to access your data

resource "aws_s3_bucket_policy" "enforce_tls" {

  bucket = aws_s3_bucket.sensitive_data.id



  policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        Sid       = "EnforceTLSRequestsOnly"

        Effect    = "Deny"

        Principal = "*"

        Action    = "s3:*"

        Resource = [

          aws_s3_bucket.sensitive_data.arn,

          "${aws_s3_bucket.sensitive_data.arn}/*"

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