terraform {
  required_version = ">= 1.3.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

# ──────────────────────────────────────────────
# Variables
# ──────────────────────────────────────────────

variable "aws_region" {
  description = "AWS region to deploy resources in."
  type        = string
  default     = "eu-west-1"
}

variable "bucket_name" {
  description = "Globally unique name for the S3 bucket."
  type        = string
}

variable "environment" {
  description = "Deployment environment tag (e.g. prod, staging)."
  type        = string
  default     = "prod"
}

variable "kms_deletion_window_days" {
  description = "Waiting period (days) before KMS key deletion (7–30)."
  type        = number
  default     = 30
}

variable "log_retention_days" {
  description = "Number of days to retain S3 access logs."
  type        = number
  default     = 90
}

# ──────────────────────────────────────────────
# KMS Key — bucket-specific encryption key
# ──────────────────────────────────────────────

resource "aws_kms_key" "s3" {
  description             = "KMS key for S3 bucket: ${var.bucket_name}"
  deletion_window_in_days = var.kms_deletion_window_days
  enable_key_rotation     = true

  tags = local.common_tags
}

resource "aws_kms_alias" "s3" {
  name          = "alias/${var.bucket_name}-s3"
  target_key_id = aws_kms_key.s3.key_id
}

# ──────────────────────────────────────────────
# Access-log bucket (receives logs from the main bucket)
# ──────────────────────────────────────────────

resource "aws_s3_bucket" "logs" {
  bucket        = "${var.bucket_name}-access-logs"
  force_destroy = false

  tags = merge(local.common_tags, { Purpose = "access-logs" })
}

resource "aws_s3_bucket_ownership_controls" "logs" {
  bucket = aws_s3_bucket.logs.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "logs" {
  bucket = aws_s3_bucket.logs.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "logs" {
  bucket = aws_s3_bucket.logs.id

  rule {
    id     = "expire-logs"
    status = "Enabled"

    expiration {
      days = var.log_retention_days
    }
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "logs" {
  bucket = aws_s3_bucket.logs.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# ──────────────────────────────────────────────
# Main bucket
# ──────────────────────────────────────────────

resource "aws_s3_bucket" "sensitive" {
  bucket        = var.bucket_name
  force_destroy = false

  tags = local.common_tags
}

# Block every form of public access
resource "aws_s3_bucket_public_access_block" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Enforce bucket-owner-enforced ownership (no ACLs)
resource "aws_s3_bucket_ownership_controls" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# SSE-KMS encryption by default
resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.s3.arn
    }
    bucket_key_enabled = true # reduces KMS API call costs
  }
}

# Enable versioning so deleted/overwritten objects are recoverable
resource "aws_s3_bucket_versioning" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  versioning_configuration {
    status = "Enabled"
  }
}

# Ship access logs to the dedicated log bucket
resource "aws_s3_bucket_logging" "sensitive" {
  bucket        = aws_s3_bucket.sensitive.id
  target_bucket = aws_s3_bucket.logs.id
  target_prefix = "s3-access-logs/${var.bucket_name}/"
}

# Lifecycle: move non-current versions to cheaper storage, then expire
resource "aws_s3_bucket_lifecycle_configuration" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  rule {
    id     = "transition-and-expire-noncurrent"
    status = "Enabled"

    noncurrent_version_transition {
      noncurrent_days = 30
      storage_class   = "STANDARD_IA"
    }

    noncurrent_version_expiration {
      noncurrent_days = 365
    }
  }

  rule {
    id     = "abort-incomplete-multipart"
    status = "Enabled"

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

# ──────────────────────────────────────────────
# Bucket policy — deny unencrypted uploads &
# enforce HTTPS-only access
# ──────────────────────────────────────────────

resource "aws_s3_bucket_policy" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id
  policy = data.aws_iam_policy_document.sensitive_bucket.json

  depends_on = [aws_s3_bucket_public_access_block.sensitive]
}

data "aws_iam_policy_document" "sensitive_bucket" {
  # Deny any request that arrives over plain HTTP
  statement {
    sid    = "DenyNonHTTPS"
    effect = "Deny"

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    actions = ["s3:*"]

    resources = [
      aws_s3_bucket.sensitive.arn,
      "${aws_s3_bucket.sensitive.arn}/*",
    ]

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  # Deny PUT requests that don't use SSE-KMS
  statement {
    sid    = "DenyUnencryptedObjectUploads"
    effect = "Deny"

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    actions = ["s3:PutObject"]

    resources = ["${aws_s3_bucket.sensitive.arn}/*"]

    condition {
      test     = "StringNotEquals"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["aws:kms"]
    }
  }

  # Deny PUT requests that use a KMS key other than the bucket's own key
  statement {
    sid    = "DenyWrongKMSKey"
    effect = "Deny"

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    actions = ["s3:PutObject"]

    resources = ["${aws_s3_bucket.sensitive.arn}/*"]

    condition {
      test     = "StringNotEqualsIfExists"
      variable = "s3:x-amz-server-side-encryption-aws-kms-key-id"
      values   = [aws_kms_key.s3.arn]
    }
  }
}

# ──────────────────────────────────────────────
# Locals
# ──────────────────────────────────────────────

locals {
  common_tags = {
    Project     = "sensitive-storage"
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}

# ──────────────────────────────────────────────
# Outputs
# ──────────────────────────────────────────────

output "bucket_id" {
  description = "Name of the sensitive-files S3 bucket."
  value       = aws_s3_bucket.sensitive.id
}

output "bucket_arn" {
  description = "ARN of the sensitive-files S3 bucket."
  value       = aws_s3_bucket.sensitive.arn
}

output "kms_key_arn" {
  description = "ARN of the KMS key used for bucket encryption."
  value       = aws_kms_key.s3.arn
}

output "log_bucket_id" {
  description = "Name of the access-log bucket."
  value       = aws_s3_bucket.logs.id
}