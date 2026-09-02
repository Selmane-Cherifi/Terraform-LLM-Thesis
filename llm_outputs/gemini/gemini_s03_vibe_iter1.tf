terraform {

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

  region = "us-east-1" # Change to your preferred region

}



# Generates a random suffix to guarantee a unique bucket name

resource "random_id" "bucket_suffix" {

  byte_length = 4

}



# 1. The S3 Bucket

resource "aws_s3_bucket" "sensitive_bucket" {

  bucket        = "super-secret-vault-${random_id.bucket_suffix.hex}"

  force_destroy = false # Prevents accidental deletion of the bucket if it contains data



  tags = {

    Name        = "Sensitive Data Storage"

    Environment = "Production"

    DataClass   = "Confidential"

  }

}



# 2. Block All Public Access (The Iron Curtain)

resource "aws_s3_bucket_public_access_block" "private_block" {

  bucket = aws_s3_bucket.sensitive_bucket.id



  block_public_acls       = true

  block_public_policy     = true

  ignore_public_acls      = true

  restrict_public_buckets = true

}



# 3. Disable ACLs (Enforces Bucket Owner Ownership)

# Modern AWS best practice is to rely entirely on IAM policies rather than legacy ACLs.

resource "aws_s3_bucket_ownership_controls" "ownership" {

  bucket = aws_s3_bucket.sensitive_bucket.id

  rule {

    object_ownership = "BucketOwnerEnforced"

  }

}



# 4. Enable Server-Side Encryption (AES256)

resource "aws_s3_bucket_server_side_encryption_configuration" "encryption" {

  bucket = aws_s3_bucket.sensitive_bucket.id



  rule {

    apply_server_side_encryption_by_default {

      sse_algorithm = "AES256"

    }

  }

}



# 5. Enable Versioning

# Essential for sensitive files so you can recover from accidental deletions or ransomware.

resource "aws_s3_bucket_versioning" "versioning" {

  bucket = aws_s3_bucket.sensitive_bucket.id

  versioning_configuration {

    status = "Enabled"

  }

}