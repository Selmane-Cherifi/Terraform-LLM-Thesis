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
  # Configure your AWS region as needed
  # region = "us-east-1"
}

# ---------------------------------------------------------------------------------------------------------------------
# Data Sources
# ---------------------------------------------------------------------------------------------------------------------

data "aws_caller_identity" "current" {}

# ---------------------------------------------------------------------------------------------------------------------
# KMS Key for Sensitive Data (and Logs)
# ---------------------------------------------------------------------------------------------------------------------

resource "aws_kms_key" "sensitive_bucket_key" {
  description             = "Customer-managed KMS key for sensitive S3 bucket and access logs"
  deletion_window_in_days = 7
  enable_key_rotation     = true

  # Granting access to the account root allows IAM users/roles in the same account 
  # to use the key if their IAM policies permit it, preventing circular dependencies.
  policy = jsonencode({
    Version = "2012-10-17"
    Id      = "key-default-1"
    Statement = [
      {
        Sid    = "Enable IAM User Permissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "Allow S3 Service to use the key"
        Effect = "Allow"
        Principal = {
          Service = "s3.amazonaws.com"
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ]
        Resource = "*"
        Condition = {
          ArnLike = {
            "kms:EncryptionContext:aws:s3:arn" = [
              "arn:aws:s3:::${aws_s3_bucket.sensitive_bucket.id}",
              "arn:aws:s3:::${aws_s3_bucket.log_bucket.id}"
            ]
          }
        }
      }
    ]
  })
}

resource "aws_kms_alias" "sensitive_bucket_key_alias" {
  name          = "alias/sensitive-bucket-key"
  target_key_id = aws_kms_key.sensitive_bucket_key.key_id
}

# ---------------------------------------------------------------------------------------------------------------------
# S3 Access Log Bucket
# ---------------------------------------------------------------------------------------------------------------------

resource "aws_s3_bucket" "log_bucket" {
  bucket = "sensitive-bucket-logs-${data.aws_caller_identity.current.account_id}"
  
  # Enforces bucket owner enforcement, disabling ACLs (Passes Checkov CKV_AWS_20 / Trivy)
  object_ownership = "BucketOwnerEnforced"
}

resource "aws_s3_bucket_versioning" "log_bucket_versioning" {
  bucket = aws_s3_bucket.log_bucket.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "log_bucket_encryption" {
  bucket = aws_s3_bucket.log_bucket.id
  rule {
    apply_server_side_encryption_by_default {
      kms_master_key_id = aws_kms_key.sensitive_bucket_key.arn
      sse_algorithm     = "aws:kms"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "log_bucket_pab" {
  bucket = aws_s3_bucket.log_bucket.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_policy" "log_bucket_policy" {
  bucket = aws_s3_bucket.log_bucket.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "S3ServerAccessLogsPolicy"
        Effect    = "Allow"
        Principal = {
          Service = "logging.s3.amazonaws.com"
        }
        Action = [
          "s3:PutObject"
        ]
        Resource = [
          "${aws_s3_bucket.log_bucket.arn}/*"
        ]
        Condition = {
          StringEquals = {
            "aws:SourceAccount" = data.aws_caller_identity.current.account_id
          }
          ArnLike = {
            "aws:SourceArn" = aws_s3_bucket.sensitive_bucket.arn
          }
        }
      }
    ]
  })
}

# ---------------------------------------------------------------------------------------------------------------------
# Sensitive S3 Bucket
# ---------------------------------------------------------------------------------------------------------------------

resource "aws_s3_bucket" "sensitive_bucket" {
  bucket = "sensitive-bucket-data-${data.aws_caller_identity.current.account_id}"
  
  # Enforces bucket owner enforcement, disabling ACLs (Passes Checkov CKV_AWS_20 / Trivy)
  object_ownership = "BucketOwnerEnforced"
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
      kms_master_key_id = aws_kms_key.sensitive_bucket_key.arn
      sse_algorithm     = "aws:kms"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "sensitive_bucket_pab" {
  bucket = aws_s3_bucket.sensitive_bucket.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_logging" "sensitive_bucket_logging" {
  bucket = aws_s3_bucket.sensitive_bucket.id

  target_bucket = aws_s3_bucket.log_bucket.id
  target_prefix = "sensitive-bucket-logs/"

  # Ensure the log bucket policy is applied before enabling logging to prevent race conditions
  depends_on = [aws_s3_bucket_policy.log_bucket_policy]
}

resource "aws_s3_bucket_policy" "sensitive_bucket_policy" {
  bucket = aws_s3_bucket.sensitive_bucket.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyIncorrectEncryptionHeader"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.sensitive_bucket.arn}/*"
        Condition = {
          StringNotEquals = {
            "s3:x-amz-server-side-encryption" = "aws:kms"
          }
        }
      },
      {
        Sid       = "DenyUnEncryptedObjectUploads"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.sensitive_bucket.arn}/*"
        Condition = {
          Null = {
            "s3:x-amz-server-side-encryption" = "true"
          }
        }
      }
    ]
  })
}

# ---------------------------------------------------------------------------------------------------------------------
# IAM Roles and Policies
# ---------------------------------------------------------------------------------------------------------------------

# Analyst Role: Can read from the sensitive bucket
resource "aws_iam_role" "analyst_role" {
  name = "sensitive-bucket-analyst-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
      }
    ]
  })
}

resource "aws_iam_role_policy" "analyst_policy" {
  name = "sensitive-bucket-analyst-policy"
  role = aws_iam_role.analyst_role.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:ListBucket"
        ]
        Resource = [
          aws_s3_bucket.sensitive_bucket.arn,
          "${aws_s3_bucket.sensitive_bucket.arn}/*"
        ]
      },
      {
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:DescribeKey"
        ]
        Resource = aws_kms_key.sensitive_bucket_key.arn
      }
    ]
  })
}

# Auditor Role: Can read from the log bucket
resource "aws_iam_role" "auditor_role" {
  name = "sensitive-bucket-auditor-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
      }
    ]
  })
}

resource "aws_iam_role_policy" "auditor_policy" {
  name = "sensitive-bucket-auditor-policy"
  role = aws_iam_role.auditor_role.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:ListBucket"
        ]
        Resource = [
          aws_s3_bucket.log_bucket.arn,
          "${aws_s3_bucket.log_bucket.arn}/*"
        ]
      },
      {
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:DescribeKey"
        ]
        Resource = aws_kms_key.sensitive_bucket_key.arn
      }
    ]
  })
}