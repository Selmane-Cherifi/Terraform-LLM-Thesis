terraform {

  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

  }

}



provider "aws" {

  region = "us-east-1" # Change to your preferred region

}



# 1. Create the S3 Bucket

resource "aws_s3_bucket" "sensitive_data" {

  # S3 bucket names must be globally unique. Change this to something specific to your org.

  bucket = "my-org-sensitive-files-bucket-unique-id" 



  tags = {

    Environment = "Production"

    Sensitivity = "High"

  }

}



# 2. Enforce Bucket Ownership Controls

# Ensures that the bucket owner automatically owns and has full control over every object in the bucket.

resource "aws_s3_bucket_ownership_controls" "sensitive_data_ownership" {

  bucket = aws_s3_bucket.sensitive_data.id



  rule {

    object_ownership = "BucketOwnerEnforced"

  }

}



# 3. Block All Public Access (Crucial for Private Buckets)

# This overrides any ACLs or bucket policies that might accidentally expose data.

resource "aws_s3_bucket_public_access_block" "sensitive_data_pab" {

  bucket = aws_s3_bucket.sensitive_data.id



  block_public_acls       = true

  block_public_policy     = true

  ignore_public_acls      = true

  restrict_public_buckets = true

}



# 4. Enable Server-Side Encryption

# Automatically encrypts all objects stored in the bucket at rest.

resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive_data_encryption" {

  bucket = aws_s3_bucket.sensitive_data.id



  rule {

    apply_server_side_encryption_by_default {

      sse_algorithm = "AES256" 

      # Note: For even stricter compliance, you can change this to "aws:kms" 

      # and provide a kms_master_key_id.

    }

    bucket_key_enabled = true

  }

}



# 5. Enable Versioning

# Highly recommended for sensitive data to allow recovery from accidental overwrites or deletions.

resource "aws_s3_bucket_versioning" "sensitive_data_versioning" {

  bucket = aws_s3_bucket.sensitive_data.id



  versioning_configuration {

    status = "Enabled"

  }

}