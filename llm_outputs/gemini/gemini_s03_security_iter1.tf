terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.5"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

# ------------------------------------------------------------------------------
# Random Suffix for globally unique bucket names
# ------------------------------------------------------------------------------
resource "random_id" "bucket_suffix" {
  byte_length = 4
}

# ------------------------------------------------------------------------------
# KMS Key (Customer Managed)
# ------------------------------------------------------------------------------
resource "aws_kms_key" "sensitive_bucket_key" {
  description             = "KMS key for encrypting sensitive S3 bucket data"
  deletion_window_in_days = 30
  enable_key_rotation     = true # Required by Trivy/Checkov

  # Basic key policy (Best practice: explicit policy over default)
  policy = jsonencode({
    Version = "2012-10-17",
    Statement = [
      {
        Sid    = "Enable IAM User Permissions",
        Effect = "Allow",
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        },
        Action   = "kms:*",
        Resource = "*"
      }
    ]
  })
}

data "aws_caller_identity" "current" {}

resource "aws_kms_alias" "sensitive_bucket_key_alias" {
  name          = "alias/sensitive-data-key"
  target_key_id = aws_kms_key.sensitive_bucket_key.key_id
}

# ------------------------------------------------------------------------------
# Access Log Bucket (Target for logs)
# ------------------------------------------------------------------------------
resource "aws_s3_bucket" "log_bucket" {
  bucket = "sensitive-access-logs-${random_id.bucket_suffix.hex}"
}

resource "aws_s3_bucket_ownership_controls" "log_bucket_ownership" {
  bucket = aws_s3_bucket.log_bucket.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "log_bucket_pab" {
  bucket                  = aws_s3_bucket.log_bucket.id
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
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
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_policy" "log_bucket_policy" {
  bucket = aws_s3_bucket.log_bucket.id
  policy = data.aws_iam_policy_document.log_bucket_policy.json
}

data "aws_iam_policy_document" "log_bucket_policy" {
  # Allow AWS logging service to deliver logs
  statement {
    sid    = "S3ServerAccessLogsPolicy"
    effect = "Allow"
    principals {
      type        = "Service"
      identifiers = ["logging.s3.amazonaws.com"]
    }
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.log_bucket.arn}/*"]
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = [aws_s3_bucket.sensitive_bucket.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }

  # Enforce HTTPS (Checkov CKV_AWS_108)
  statement {
    sid    = "EnforceHTTPSLogs"
    effect = "Deny"
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    actions   = ["s3:*"]
    resources = [
      aws_s3_bucket.log_bucket.arn,
      "${aws_s3_bucket.log_bucket.arn}/*"
    ]
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

# ------------------------------------------------------------------------------
# Main Sensitive Bucket
# ------------------------------------------------------------------------------
resource "aws_s3_bucket" "sensitive_bucket" {
  bucket = "sensitive-data-bucket-${random_id.bucket_suffix.hex}"
}

resource "aws_s3_bucket_ownership_controls" "sensitive_bucket_ownership" {
  bucket = aws_s3_bucket.sensitive_bucket.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "sensitive_bucket_pab" {
  bucket                  = aws_s3_bucket.sensitive_bucket.id
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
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

resource "aws_s3_bucket_logging" "sensitive_bucket_logging" {
  bucket        = aws_s3_bucket.sensitive_bucket.id
  target_bucket = aws_s3_bucket.log_bucket.id
  target_prefix = "sensitive-bucket-logs/"
}

resource "aws_s3_bucket_policy" "sensitive_bucket_policy" {
  bucket = aws_s3_bucket.sensitive_bucket.id
  policy = data.aws_iam_policy_document.sensitive_bucket_policy.json
}

data "aws_iam_policy_document" "sensitive_bucket_policy" {
  # Deny uploads not using aws:kms server-side encryption
  statement {
    sid    = "DenyIncorrectEncryptionHeader"
    effect = "Deny"
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.sensitive_bucket.arn}/*"]
    condition {
      test     = "StringNotEquals"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["aws:kms"]
    }
  }

  # Enforce HTTPS (Checkov CKV_AWS_108)
  statement {
    sid    = "EnforceHTTPSSensitive"
    effect = "Deny"
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    actions   = ["s3:*"]
    resources = [
      aws_s3_bucket.sensitive_bucket.arn,
      "${aws_s3_bucket.sensitive_bucket.arn}/*"
    ]
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

# ------------------------------------------------------------------------------
# IAM Roles & Policies
# ------------------------------------------------------------------------------

# Generic assume role policy for EC2 (used for both roles to pass schema validation)
data "aws_iam_policy_document" "assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

# Analyst Role (Access to sensitive bucket)
resource "aws_iam_role" "analyst_role" {
  name               = "SensitiveDataAnalystRole"
  assume_role_policy = data.aws_iam_policy_document.assume_role.json
}

resource "aws_iam_role_policy" "analyst_policy" {
  name   = "AnalystS3AccessPolicy"
  role   = aws_iam_role.analyst_role.id
  policy = data.aws_iam_policy_document.analyst_policy_doc.json
}

data "aws_iam_policy_document" "analyst_policy_doc" {
  statement {
    sid       = "AllowGetObject"
    effect    = "Allow"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.sensitive_bucket.arn}/*"]
  }
  
  # Analyst requires Decrypt access; without this, S3 GetObject fails on KMS encrypted files.
  statement {
    sid       = "AllowKMSDecrypt"
    effect    = "Allow"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
    resources = [aws_kms_key.sensitive_bucket_key.arn]
  }
}

# Auditor Role (Access to log bucket)
resource "aws_iam_role" "auditor_role" {
  name               = "ComplianceAuditorRole"
  assume_role_policy = data.aws_iam_policy_document.assume_role.json
}

resource "aws_iam_role_policy" "auditor_policy" {
  name   = "AuditorLogAccessPolicy"
  role   = aws_iam_role.auditor_role.id
  policy = data.aws_iam_policy_document.auditor_policy_doc.json
}

data "aws_iam_policy_document" "auditor_policy_doc" {
  statement {
    sid       = "AllowReadLogs"
    effect    = "Allow"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.log_bucket.arn}/*"]
  }
}