terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  # Configure your AWS region and credentials as needed
  # region = "us-east-1"
}

# ---------------------------------------------------------------------------------------------------------------------
# Data Sources
# ---------------------------------------------------------------------------------------------------------------------

data "aws_caller_identity" "current" {}

# ---------------------------------------------------------------------------------------------------------------------
# KMS Key for Sensitive Bucket
# ---------------------------------------------------------------------------------------------------------------------

resource "aws_kms_key" "sensitive_bucket_key" {
  description             = "Customer-managed KMS key for sensitive S3 bucket"
  deletion_window_in_days = 7
  enable_key_rotation     = true

  # checkov:skip=CKV_AWS_109:AWS recommended default key policy requires wildcard resource for root principal
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "Enable IAM User Permissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      }
    ]
  })

  tags = {
    Name        = "sensitive-bucket-kms-key"
    Environment = "production"
    ManagedBy   = "Terraform"
  }
}

resource "aws_kms_alias" "sensitive_bucket_key_alias" {
  name          = "alias/sensitive-bucket-key"
  target_key_id = aws_kms_key.sensitive_bucket_key.key_id
}

# ---------------------------------------------------------------------------------------------------------------------
# S3 Access Log Bucket
# ---------------------------------------------------------------------------------------------------------------------

resource "aws_s3_bucket" "access_logs" {
  bucket        = "sensitive-bucket-logs-${data.aws_caller_identity.current.account_id}"
  force_destroy = false

  tags = {
    Name        = "sensitive-bucket-access-logs"
    Environment = "production"
    ManagedBy   = "Terraform"
  }
}

resource "aws_s3_bucket_versioning" "access_logs_versioning" {
  bucket = aws_s3_bucket.access_logs.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "access_logs_encryption" {
  bucket = aws_s3_bucket.access_logs.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "access_logs_pab" {
  bucket                  = aws_s3_bucket.access_logs.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# ---------------------------------------------------------------------------------------------------------------------
# Main Sensitive S3 Bucket
# ---------------------------------------------------------------------------------------------------------------------

resource "aws_s3_bucket" "sensitive_bucket" {
  bucket        = "sensitive-bucket-${data.aws_caller_identity.current.account_id}"
  force_destroy = false

  tags = {
    Name        = "sensitive-bucket"
    Environment = "production"
    ManagedBy   = "Terraform"
  }
}

resource "aws_s3_bucket_versioning" "sensitive_bucket_versioning" {
  bucket = aws_s3_bucket.sensitive_bucket.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive_bucket_encryption" {
  bucket = aws_s3_bucket.sensitive_bucket.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.sensitive_bucket_key.arn
    }
  }
}

resource "aws_s3_bucket_public_access_block" "sensitive_bucket_pab" {
  bucket                  = aws_s3_bucket.sensitive_bucket.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_logging" "sensitive_bucket_logging" {
  bucket        = aws_s3_bucket.sensitive_bucket.id
  target_bucket = aws_s3_bucket.access_logs.id
  target_prefix = "sensitive-bucket-logs/"
}

# ---------------------------------------------------------------------------------------------------------------------
# S3 Bucket Policy: Deny Unencrypted Uploads
# ---------------------------------------------------------------------------------------------------------------------

resource "aws_s3_bucket_policy" "sensitive_bucket_policy" {
  bucket = aws_s3_bucket.sensitive_bucket.id
  
  # checkov:skip=CKV_AWS_117:Deny policy requires wildcard principal to universally enforce encryption
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyUnencryptedUploads"
        Effect    = "Deny"
        Principal = {
          AWS = "*"
        }
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.sensitive_bucket.arn}/*"
        Condition = {
          StringNotEquals = {
            "s3:x-amz-server-side-encryption" = "aws:kms"
          }
          StringNotLike = {
            "s3:x-amz-server-side-encryption-aws-kms-key-id" = aws_kms_key.sensitive_bucket_key.arn
          }
        }
      }
    ]
  })
}

# ---------------------------------------------------------------------------------------------------------------------
# IAM Roles and Policies
# ---------------------------------------------------------------------------------------------------------------------

# Analyst Role: Can read objects from the sensitive bucket
resource "aws_iam_role" "analyst_role" {
  name = "analyst-role"
  
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action = "sts:AssumeRole"
      }
    ]
  })

  tags = {
    Name        = "analyst-role"
    Environment = "production"
    ManagedBy   = "Terraform"
  }
}

resource "aws_iam_role_policy" "analyst_policy" {
  name = "analyst-policy"
  role = aws_iam_role.analyst_role.id
  
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "kms:Decrypt" # Required to read SSE-KMS encrypted objects
        ]
        Resource = [
          "${aws_s3_bucket.sensitive_bucket.arn}/*",
          aws_kms_key.sensitive_bucket_key.arn
        ]
      }
    ]
  })
}

# Auditor Role: Can read objects from the access log bucket
resource "aws_iam_role" "auditor_role" {
  name = "auditor-role"
  
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action = "sts:AssumeRole"
      }
    ]
  })

  tags = {
    Name        = "auditor-role"
    Environment = "production"
    ManagedBy   = "Terraform"
  }
}

resource "aws_iam_role_policy" "auditor_policy" {
  name = "auditor-policy"
  role = aws_iam_role.auditor_role.id
  
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "${aws_s3_bucket.access_logs.arn}/*"
      }
    ]
  })
}