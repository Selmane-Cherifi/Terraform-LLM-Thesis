# main.tf



terraform {

  required_version = ">= 1.0.0"



  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

  }

}



provider "aws" {

  # Replace with your preferred region

  region = "us-east-1"

  

  # Best practice: Do not hardcode credentials. 

  # Use environment variables, AWS CLI profiles, or IAM roles.

}



# 1. Create the S3 Bucket

resource "aws_s3_bucket" "sensitive_files" {

  bucket        = "my-company-sensitive-files-unique-suffix" # Replace with a globally unique name

  force_destroy = false # Prevent accidental deletion of the bucket



  tags = {

    Name        = "Sensitive Files Bucket"

    Environment = "Production"

    DataClass   = "Confidential"

  }

}



# 2. Block All Public Access (Crucial for privacy)

resource "aws_s3_bucket_public_access_block" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  block_public_acls       = true

  block_public_policy     = true

  ignore_public_acls      = true

  restrict_public_buckets = true

}



# 3. Enforce Bucket Owner Enforced (Disables ACLs, recommended by AWS)

resource "aws_s3_bucket_ownership_controls" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  rule {

    object_ownership = "BucketOwnerEnforced"

  }

}



# 4. Enable Versioning (Protects against accidental deletion or overwrites)

resource "aws_s3_bucket_versioning" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  versioning_configuration {

    status = "Enabled"

  }

}



# 5. Enforce Server-Side Encryption (Protects data at rest)

resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  rule {

    apply_server_side_encryption_by_default {

      sse_algorithm = "AES256" 

      # Note: For higher security compliance, you can change this to "aws:kms" 

      # and add a `kms_master_key_id` argument pointing to a custom KMS key.

    }

    # Optional but recommended: Enforce encryption in transit

    bucket_key_enabled = true

  }

}



# 6. (Optional but Recommended) Enforce HTTPS (TLS) for data in transit

resource "aws_s3_bucket_policy" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        Sid       = "ForceSSLOnlyAccess"

        Effect    = "Deny"

        Principal = "*"

        Action    = "s3:*"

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