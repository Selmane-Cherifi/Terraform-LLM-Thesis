###############################################################################
# Provider Configuration
###############################################################################

terraform {
  required_version = ">= 1.5.0"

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

###############################################################################
# Variables
###############################################################################

variable "aws_region" {
  description = "AWS region to deploy resources into"
  type        = string
  default     = "us-east-1"
}

variable "bucket_name" {
  description = "Globally unique name for the S3 bucket"
  type        = string
}

variable "environment" {
  description = "Deployment environment (e.g. dev, staging, prod)"
  type        = string
  default     = "prod"
}

variable "kms_deletion_window_days" {
  description = "Number of days before a scheduled KMS key deletion takes effect (7–30)"
  type        = number
  default     = 30
}

variable "log_bucket_name" {
  description = "Name of a pre-existing S3 bucket to receive server-access logs. Leave empty to skip access logging."
  type        = string
  default     = ""
}

###############################################################################
# KMS Customer-Managed Key (CMK) for server-side encryption
###############################################################################

resource "aws_kms_key" "s3_cmk" {
  description             = "CMK for encrypting sensitive files in ${var.bucket_name}"
  deletion_window_in_days = var.kms_deletion_window_days
  enable_key_rotation     = true

  tags = local.common_tags
}

resource "aws_kms_alias" "s3_cmk_alias" {
  name          = "alias/${var.bucket_name}-s3-cmk"
  target_key_id = aws_kms_key.s3_cmk.key_id
}

###############################################################################
# S3 Bucket
###############################################################################

resource "aws_s3_bucket" "sensitive_files" {
  bucket = var.bucket_name

  # Prevent accidental deletion of the bucket and its contents
  lifecycle {
    prevent_destroy = true
  }

  tags = local.common_tags
}

# ── Ownership & ACL ──────────────────────────────────────────────────────────

resource "aws_s3_bucket_ownership_controls" "sensitive_files" {
  bucket = aws_s3_bucket.sensitive_files.id

  rule {
    # Disable ACLs; the bucket owner automatically owns every object
    object_ownership = "BucketOwnerEnforced"
  }
}

# ── Block all public access ──────────────────────────────────────────────────

resource "aws_s3_bucket_public_access_block" "sensitive_files" {
  bucket = aws_s3_bucket.sensitive_files.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# ── Versioning ───────────────────────────────────────────────────────────────

resource "aws_s3_bucket_versioning" "sensitive_files" {
  bucket = aws_s3_bucket.sensitive_files.id

  versioning_configuration {
    status = "Enabled"
  }
}

# ── Server-side encryption (SSE-KMS) ─────────────────────────────────────────

resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive_files" {
  bucket = aws_s3_bucket.sensitive_files.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.s3_cmk.arn
    }

    # Reject unencrypted PUT requests
    bucket_key_enabled = true
  }
}

# ── Object lifecycle ─────────────────────────────────────────────────────────

resource "aws_s3_bucket_lifecycle_configuration" "sensitive_files" {
  # Versioning must be enabled before lifecycle rules are applied
  depends_on = [aws_s3_bucket_versioning.sensitive_files]

  bucket = aws_s3_bucket.sensitive_files.id

  # Move non-current versions to cheaper storage, then expire them
  rule {
    id     = "expire-old-versions"
    status = "Enabled"

    noncurrent_version_transition {
      noncurrent_days = 30
      storage_class   = "STANDARD_IA"
    }

    noncurrent_version_expiration {
      noncurrent_days = 90
    }
  }

  # Clean up incomplete multipart uploads automatically
  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

# ── Server-access logging (optional) ─────────────────────────────────────────

resource "aws_s3_bucket_logging" "sensitive_files" {
  count = var.log_bucket_name != "" ? 1 : 0

  bucket        = aws_s3_bucket.sensitive_files.id
  target_bucket = var.log_bucket_name
  target_prefix = "${var.bucket_name}/access-logs/"
}

# ── Bucket policy ─────────────────────────────────────────────────────────────

resource "aws_s3_bucket_policy" "sensitive_files" {
  # Ensure public-access block is applied before the policy so Terraform
  # does not race against the block restrictions
  depends_on = [aws_s3_bucket_public_access_block.sensitive_files]

  bucket = aws_s3_bucket.sensitive_files.id
  policy = data.aws_iam_policy_document.bucket_policy.json
}

data "aws_iam_policy_document" "bucket_policy" {
  # Deny any request that does not use HTTPS (TLS in transit)
  statement {
    sid    = "DenyNonHTTPS"
    effect = "Deny"

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    actions = ["s3:*"]

    resources = [
      aws_s3_bucket.sensitive_files.arn,
      "${aws_s3_bucket.sensitive_files.arn}/*",
    ]

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  # Deny uploads that request server-side encryption other than aws:kms
  statement {
    sid    = "DenyIncorrectEncryptionHeader"
    effect = "Deny"

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    actions = ["s3:PutObject"]

    resources = ["${aws_s3_bucket.sensitive_files.arn}/*"]

    condition {
      test     = "StringNotEquals"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["aws:kms"]
    }
  }

  # Deny unencrypted uploads (missing the encryption header entirely)
  statement {
    sid    = "DenyUnencryptedUploads"
    effect = "Deny"

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    actions = ["s3:PutObject"]

    resources = ["${aws_s3_bucket.sensitive_files.arn}/*"]

    condition {
      test     = "Null"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["true"]
    }
  }
}

###############################################################################
# Local values
###############################################################################

locals {
  common_tags = {
    Name        = var.bucket_name
    Environment = var.environment
    ManagedBy   = "Terraform"
    Sensitivity = "High"
  }
}

###############################################################################
# Outputs
###############################################################################

output "bucket_id" {
  description = "The name of the S3 bucket"
  value       = aws_s3_bucket.sensitive_files.id
}

output "bucket_arn" {
  description = "The ARN of the S3 bucket"
  value       = aws_s3_bucket.sensitive_files.arn
}

output "bucket_region" {
  description = "The AWS region the bucket was created in"
  value       = aws_s3_bucket.sensitive_files.region
}

output "kms_key_arn" {
  description = "The ARN of the KMS CMK used for bucket encryption"
  value       = aws_kms_key.s3_cmk.arn
}

output "kms_key_alias" {
  description = "The alias of the KMS CMK"
  value       = aws_kms_alias.s3_cmk_alias.name
}