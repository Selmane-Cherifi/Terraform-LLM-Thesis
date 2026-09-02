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

  # Replace with your target AWS region

  region = "us-east-1" 

}



# ------------------------------------------------------------------------------

# 1. Random Suffix for Globally Unique Bucket Name

# ------------------------------------------------------------------------------

resource "random_id" "bucket_suffix" {

  byte_length = 4

}



# ------------------------------------------------------------------------------

# 2. The S3 Bucket

# ------------------------------------------------------------------------------

resource "aws_s3_bucket" "sensitive_files" {

  bucket = "org-sensitive-files-${random_id.bucket_suffix.hex}"



  tags = {

    Name        = "Sensitive Files Bucket"

    Environment = "Production"

    DataClass   = "Confidential"

  }

}



# ------------------------------------------------------------------------------

# 3. Block All Public Access (Mandatory for privacy)

# ------------------------------------------------------------------------------

resource "aws_s3_bucket_public_access_block" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  block_public_acls       = true

  block_public_policy     = true

  ignore_public_acls      = true

  restrict_public_buckets = true

}



# ------------------------------------------------------------------------------

# 4. Enable Versioning (Protects against accidental deletion or overwrite)

# ------------------------------------------------------------------------------

resource "aws_s3_bucket_versioning" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id

  

  versioning_configuration {

    status = "Enabled"

  }

}



# ------------------------------------------------------------------------------

# 5. Enforce Server-Side Encryption (AES-256)

# ------------------------------------------------------------------------------

resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  rule {

    apply_server_side_encryption_by_default {

      sse_algorithm = "AES256"

    }

    # Optional: Set to true if you want to use S3 Bucket Keys to reduce KMS costs 

    # (Note: Bucket Keys are primarily for aws:kms, but harmless to declare here)

    bucket_key_enabled = false 

  }

}



# ------------------------------------------------------------------------------

# 6. Strict Bucket Policy 

# Denies unencrypted uploads and denies any non-HTTPS (insecure) connections

# ------------------------------------------------------------------------------

resource "aws_s3_bucket_policy" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        # Force all new objects to be encrypted

        Sid       = "DenyUnencryptedObjectUploads"

        Effect    = "Deny"

        Principal = "*"

        Action    = "s3:PutObject"

        Resource  = "${aws_s3_bucket.sensitive_files.arn}/*"

        Condition = {

          StringNotEquals = {

            "s3:x-amz-server-side-encryption" = "AES256"

          }

        }

      },

      {

        # Force all traffic to use HTTPS (TLS)

        Sid       = "DenyInsecureConnections"

        Effect    = "Deny"

        Principal = "*"

        Action    = "s3:*"

        Resource  = [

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



  # Ensure the public access block is in place before applying a policy 

  # to avoid any race conditions with AWS validation.

  depends_on = [aws_s3_bucket_public_access_block.sensitive_files]

}