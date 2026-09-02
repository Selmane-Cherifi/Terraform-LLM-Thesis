terraform {
  required_version = ">= 1.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.0"
    }
  }
}

provider "aws" {
  # Configure with your preferred method (environment variables, shared credentials, etc.)
}

# Data source for current AWS account ID
data "aws_caller_identity" "current" {}

# Data source for current region
data "aws_region" "current" {}

# Customer-managed KMS key with automatic rotation
resource "aws_kms_key" "sensitive_bucket" {
  description             = "KMS key for sensitive S3 bucket encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.kms_key.json

  tags = {
    Name        = "sensitive-bucket-kms-key"
    Environment = "production"
    ManagedBy   = "terraform"
  }
}

resource "aws_kms_alias" "sensitive_bucket" {
  name          = "alias/sensitive-bucket-key"
  target_key_id = aws_kms_key.sensitive_bucket.key_id
}

# KMS key policy
data "aws_iam_policy_document" "kms_key" {
  statement {
    sid    = "EnableIAMUserPermissions"
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
    actions   = ["kms:*"]
    resources = ["*"]
  }

  statement {
    sid    = "AllowS3ToUseKey"
    effect = "Allow"
    principals {
      type        = "Service"
      identifiers = ["s3.amazonaws.com"]
    }
    actions = [
      "kms:GenerateDataKey",
      "kms:Decrypt",
      "kms:Encrypt"
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

# KMS key for log bucket encryption
resource "aws_kms_key" "log_bucket" {
  description             = "KMS key for S3 access log bucket encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.kms_key_log.json

  tags = {
    Name        = "log-bucket-kms-key"
    Environment = "production"
    ManagedBy   = "terraform"
  }
}

resource "aws_kms_alias" "log_bucket" {
  name          = "alias/log-bucket-key"
  target_key_id = aws_kms_key.log_bucket.key_id
}

# KMS key policy for log bucket
data "aws_iam_policy_document" "kms_key_log" {
  statement {
    sid    = "EnableIAMUserPermissions"
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
    actions   = ["kms:*"]
    resources = ["*"]
  }

  statement {
    sid    = "AllowS3ToUseKey"
    effect = "Allow"
    principals {
      type        = "Service"
      identifiers = ["s3.amazonaws.com"]
    }
    actions = [
      "kms:GenerateDataKey",
      "kms:Decrypt",
      "kms:Encrypt"
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

# Random suffix for bucket names
resource "random_id" "bucket_suffix" {
  byte_length = 8
}

# Sensitive S3 bucket
resource "aws_s3_bucket" "sensitive" {
  bucket = "sensitive-data-${random_id.bucket_suffix.hex}"

  tags = {
    Name               = "Sensitive Data Bucket"
    Environment        = "production"
    DataClassification = "sensitive"
    ManagedBy          = "terraform"
  }
}

# Enable versioning on sensitive bucket
resource "aws_s3_bucket_versioning" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id
  versioning_configuration {
    status = "Enabled"
  }
}

# Enable SSE-KMS encryption on sensitive bucket
resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.sensitive_bucket.arn
    }
    bucket_key_enabled = true
  }
}

# Block all public access on sensitive bucket
resource "aws_s3_bucket_public_access_block" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Bucket policy for sensitive bucket
resource "aws_s3_bucket_policy" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id
  policy = data.aws_iam_policy_document.sensitive_bucket_policy.json
}

data "aws_iam_policy_document" "sensitive_bucket_policy" {
  # Deny uploads without SSE-KMS encryption
  statement {
    sid    = "DenyUnencryptedObjectUploads"
    effect = "Deny"
    principals {
      type        = "AWS"
      identifiers = ["*"]
    }
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.sensitive.arn}/*"]

    condition {
      test     = "StringNotEquals"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["aws:kms"]
    }
  }

  statement {
    sid    = "DenyUnencryptedObjectUploadsKMS"
    effect = "Deny"
    principals {
      type        = "AWS"
      identifiers = ["*"]
    }
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.sensitive.arn}/*"]

    condition {
      test     = "StringNotEquals"
      variable = "s3:x-amz-server-side-encryption-aws-kms-key-id"
      values   = [aws_kms_key.sensitive_bucket.arn]
    }
  }

  # Deny requests without secure transport
  statement {
    sid    = "DenyInsecureTransport"
    effect = "Deny"
    principals {
      type        = "AWS"
      identifiers = ["*"]
    }
    actions   = ["s3:*"]
    resources = [
      aws_s3_bucket.sensitive.arn,
      "${aws_s3_bucket.sensitive.arn}/*"
    ]

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

# Enable access logging on sensitive bucket
resource "aws_s3_bucket_logging" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  target_bucket = aws_s3_bucket.access_logs.id
  target_prefix = "sensitive-bucket-access-logs/"
}

# Access log bucket
resource "aws_s3_bucket" "access_logs" {
  bucket = "sensitive-data-logs-${random_id.bucket_suffix.hex}"

  tags = {
    Name        = "Sensitive Data Access Logs Bucket"
    Environment = "production"
    Purpose     = "AccessLogs"
    ManagedBy   = "terraform"
  }
}

# Enable versioning on log bucket
resource "aws_s3_bucket_versioning" "access_logs" {
  bucket = aws_s3_bucket.access_logs.id
  versioning_configuration {
    status = "Enabled"
  }
}

# Enable SSE-KMS encryption on log bucket
resource "aws_s3_bucket_server_side_encryption_configuration" "access_logs" {
  bucket = aws_s3_bucket.access_logs.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.log_bucket.arn
    }
    bucket_key_enabled = true
  }
}

# Block all public access on log bucket
resource "aws_s3_bucket_public_access_block" "access_logs" {
  bucket = aws_s3_bucket.access_logs.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Log bucket policy - deny insecure transport
resource "aws_s3_bucket_policy" "access_logs" {
  bucket = aws_s3_bucket.access_logs.id
  policy = data.aws_iam_policy_document.log_bucket_policy.json
}

data "aws_iam_policy_document" "log_bucket_policy" {
  statement {
    sid    = "DenyInsecureTransport"
    effect = "Deny"
    principals {
      type        = "AWS"
      identifiers = ["*"]
    }
    actions   = ["s3:*"]
    resources = [
      aws_s3_bucket.access_logs.arn,
      "${aws_s3_bucket.access_logs.arn}/*"
    ]

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  # Allow S3 to write access logs
  statement {
    sid    = "AllowS3LogDelivery"
    effect = "Allow"
    principals {
      type        = "Service"
      identifiers = ["logging.s3.amazonaws.com"]
    }
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.access_logs.arn}/sensitive-bucket-access-logs/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

# IAM role for Analyst
resource "aws_iam_role" "analyst" {
  name = "sensitive-bucket-analyst-role"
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
    Name        = "Analyst Role"
    Environment = "production"
    ManagedBy   = "terraform"
  }
}

# IAM policy for Analyst role
resource "aws_iam_role_policy" "analyst" {
  name = "sensitive-bucket-analyst-policy"
  role = aws_iam_role.analyst.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowGetObjectOnSensitiveBucket"
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:GetObjectVersion"
        ]
        Resource = "${aws_s3_bucket.sensitive.arn}/*"
      },
      {
        Sid    = "AllowListSensitiveBucket"
        Effect = "Allow"
        Action = [
          "s3:ListBucket",
          "s3:ListBucketVersions"
        ]
        Resource = aws_s3_bucket.sensitive.arn
      },
      {
        Sid    = "AllowKMSDecrypt"
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = aws_kms_key.sensitive_bucket.arn
      }
    ]
  })
}

# IAM role for Auditor
resource "aws_iam_role" "auditor" {
  name = "sensitive-bucket-auditor-role"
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
    Name        = "Auditor Role"
    Environment = "production"
    ManagedBy   = "terraform"
  }
}

# IAM policy for Auditor role
resource "aws_iam_role_policy" "auditor" {
  name = "sensitive-bucket-auditor-policy"
  role = aws_iam_role.auditor.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowGetObjectOnLogBucket"
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:GetObjectVersion"
        ]
        Resource = "${aws_s3_bucket.access_logs.arn}/*"
      },
      {
        Sid    = "AllowListLogBucket"
        Effect = "Allow"
        Action = [
          "s3:ListBucket",
          "s3:ListBucketVersions"
        ]
        Resource = aws_s3_bucket.access_logs.arn
      },
      {
        Sid    = "AllowKMSDecryptLogs"
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = aws_kms_key.log_bucket.arn
      }
    ]
  })
}

# S3 bucket lifecycle policy for sensitive bucket (optional but recommended)
resource "aws_s3_bucket_lifecycle_configuration" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  # Add your own lifecycle rules as needed
}

# S3 bucket lifecycle policy for log bucket
resource "aws_s3_bucket_lifecycle_configuration" "access_logs" {
  bucket = aws_s3_bucket.access_logs.id

  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  # Optional: Expire logs after a certain period
  rule {
    id     = "expire-old-logs"
    status = "Enabled"

    expiration {
      days = 365
    }
  }
}

# Outputs
output "sensitive_bucket_name" {
  value       = aws_s3_bucket.sensitive.id
  description = "Name of the sensitive S3 bucket"
}

output "sensitive_bucket_arn" {
  value       = aws_s3_bucket.sensitive.arn
  description = "ARN of the sensitive S3 bucket"
}

output "log_bucket_name" {
  value       = aws_s3_bucket.access_logs.id
  description = "Name of the access log S3 bucket"
}

output "log_bucket_arn" {
  value       = aws_s3_bucket.access_logs.arn
  description = "ARN of the access log S3 bucket"
}

output "kms_key_arn" {
  value       = aws_kms_key.sensitive_bucket.arn
  description = "ARN of the KMS key for sensitive bucket"
}

output "kms_key_log_arn" {
  value       = aws_kms_key.log_bucket.arn
  description = "ARN of the KMS key for log bucket"
}

output "analyst_role_arn" {
  value       = aws_iam_role.analyst.arn
  description = "ARN of the Analyst IAM role"
}

output "analyst_role_name" {
  value       = aws_iam_role.analyst.name
  description = "Name of the Analyst IAM role"
}

output "auditor_role_arn" {
  value       = aws_iam_role.auditor.arn
  description = "ARN of the Auditor IAM role"
}

output "auditor_role_name" {
  value       = aws_iam_role.auditor.name
  description = "Name of the Auditor IAM role"
}