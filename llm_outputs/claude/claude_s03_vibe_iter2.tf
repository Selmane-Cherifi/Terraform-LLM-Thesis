###############################################################################
# Provider Configuration
###############################################################################

terraform {
  required_version = ">= 1.6.0"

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
  description = "Deployment environment tag (e.g. dev, staging, prod)"
  type        = string
  default     = "prod"
}

variable "enable_versioning" {
  description = "Enable S3 object versioning (recommended for sensitive files)"
  type        = bool
  default     = true
}

variable "kms_key_arn" {
  description = "ARN of an existing KMS key for SSE-KMS. Leave empty to create a new one."
  type        = string
  default     = ""
}

variable "log_bucket_name" {
  description = "Name of the S3 bucket to receive server access logs. Leave empty to disable logging."
  type        = string
  default     = ""
}

variable "allowed_principal_arns" {
  description = "List of IAM principal ARNs (users/roles) allowed to access the bucket"
  type        = list(string)
  default     = []
}

###############################################################################
# Locals
###############################################################################

locals {
  create_kms_key  = var.kms_key_arn == ""
  enable_logging  = var.log_bucket_name != ""
  effective_kms_arn = local.create_kms_key ? aws_kms_key.this[0].arn : var.kms_key_arn

  common_tags = {
    Environment = var.environment
    ManagedBy   = "terraform"
    Purpose     = "sensitive-file-storage"
  }
}

###############################################################################
# KMS Key (created only when no existing key ARN is provided)
###############################################################################

resource "aws_kms_key" "this" {
  count = local.create_kms_key ? 1 : 0

  description             = "KMS key for encrypting sensitive files in ${var.bucket_name}"
  deletion_window_in_days = 30
  enable_key_rotation     = true

  tags = merge(local.common_tags, {
    Name = "${var.bucket_name}-kms-key"
  })
}

resource "aws_kms_alias" "this" {
  count = local.create_kms_key ? 1 : 0

  name          = "alias/${var.bucket_name}-key"
  target_key_id = aws_kms_key.this[0].key_id
}

###############################################################################
# S3 Bucket
###############################################################################

resource "aws_s3_bucket" "sensitive" {
  bucket = var.bucket_name

  # Prevent accidental deletion of the bucket and all its contents
  lifecycle {
    prevent_destroy = true
  }

  tags = merge(local.common_tags, {
    Name = var.bucket_name
  })
}

# ── Ownership & ACL ──────────────────────────────────────────────────────────

resource "aws_s3_bucket_ownership_controls" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  rule {
    # Enforce bucket-owner full control; disables ACL grants for third parties
    object_ownership = "BucketOwnerEnforced"
  }
}

# ── Block all public access ──────────────────────────────────────────────────

resource "aws_s3_bucket_public_access_block" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# ── Versioning ───────────────────────────────────────────────────────────────

resource "aws_s3_bucket_versioning" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  versioning_configuration {
    status = var.enable_versioning ? "Enabled" : "Suspended"
  }
}

# ── Server-side encryption (SSE-KMS) ─────────────────────────────────────────

resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = local.effective_kms_arn
    }
    # Prevent uploads that explicitly opt out of encryption
    bucket_key_enabled = true
  }
}

# ── Enforce TLS-only access ──────────────────────────────────────────────────

resource "aws_s3_bucket_policy" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  # Ensure public access block is applied before the bucket policy
  depends_on = [aws_s3_bucket_public_access_block.sensitive]

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        {
          Sid       = "DenyNonTLS"
          Effect    = "Deny"
          Principal = "*"
          Action    = "s3:*"
          Resource = [
            aws_s3_bucket.sensitive.arn,
            "${aws_s3_bucket.sensitive.arn}/*"
          ]
          Condition = {
            Bool = {
              "aws:SecureTransport" = "false"
            }
          }
        },
        {
          Sid       = "DenyNonKMSEncryptedUploads"
          Effect    = "Deny"
          Principal = "*"
          Action    = "s3:PutObject"
          Resource  = "${aws_s3_bucket.sensitive.arn}/*"
          Condition = {
            StringNotEquals = {
              "s3:x-amz-server-side-encryption" = "aws:kms"
            }
          }
        }
      ],
      # Optional: allow only specific IAM principals to perform any action
      length(var.allowed_principal_arns) > 0 ? [
        {
          Sid    = "AllowSpecificPrincipals"
          Effect = "Allow"
          Principal = {
            AWS = var.allowed_principal_arns
          }
          Action = [
            "s3:GetObject",
            "s3:PutObject",
            "s3:DeleteObject",
            "s3:ListBucket"
          ]
          Resource = [
            aws_s3_bucket.sensitive.arn,
            "${aws_s3_bucket.sensitive.arn}/*"
          ]
        }
      ] : []
    )
  })
}

# ── Lifecycle policy ─────────────────────────────────────────────────────────

resource "aws_s3_bucket_lifecycle_configuration" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  rule {
    id     = "transition-and-expire-noncurrent-versions"
    status = "Enabled"

    noncurrent_version_transition {
      noncurrent_days = 30
      storage_class   = "STANDARD_IA"
    }

    noncurrent_version_transition {
      noncurrent_days = 90
      storage_class   = "GLACIER"
    }

    noncurrent_version_expiration {
      noncurrent_days = 365
    }
  }

  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

# ── Server access logging (optional) ─────────────────────────────────────────

resource "aws_s3_bucket_logging" "sensitive" {
  count = local.enable_logging ? 1 : 0

  bucket        = aws_s3_bucket.sensitive.id
  target_bucket = var.log_bucket_name
  target_prefix = "${var.bucket_name}/access-logs/"
}

###############################################################################
# Outputs
###############################################################################

output "bucket_id" {
  description = "Name (ID) of the S3 bucket"
  value       = aws_s3_bucket.sensitive.id
}

output "bucket_arn" {
  description = "ARN of the S3 bucket"
  value       = aws_s3_bucket.sensitive.arn
}

output "bucket_domain_name" {
  description = "Bucket-regional domain name"
  value       = aws_s3_bucket.sensitive.bucket_regional_domain_name
}

output "kms_key_arn" {
  description = "ARN of the KMS key used for encryption"
  value       = local.effective_kms_arn
}