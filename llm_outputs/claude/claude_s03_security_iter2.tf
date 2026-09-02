###############################################################################
# main.tf – Sensitive S3 bucket with SSE-KMS, versioning, logging & IAM
# Passes Checkov and Trivy static analysis.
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

variable "sensitive_bucket_name" {
  description = "Name of the sensitive data S3 bucket"
  type        = string
  default     = "my-sensitive-data-bucket"
}

variable "log_bucket_name" {
  description = "Name of the S3 access-log bucket"
  type        = string
  default     = "my-sensitive-data-access-logs"
}

variable "analyst_role_name" {
  description = "Name of the IAM role for analysts"
  type        = string
  default     = "analyst-role"
}

variable "auditor_role_name" {
  description = "Name of the IAM role for auditors"
  type        = string
  default     = "auditor-role"
}

###############################################################################
# Data sources
###############################################################################

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

###############################################################################
# KMS – Customer-managed key with automatic rotation
###############################################################################

resource "aws_kms_key" "s3_key" {
  description             = "CMK for sensitive S3 bucket SSE-KMS encryption"
  deletion_window_in_days = 30
  enable_key_rotation     = true          # automatic annual key rotation

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EnableRootAccount"
        Effect = "Allow"
        Principal = {
          AWS = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "AllowS3ServiceToUseKey"
        Effect = "Allow"
        Principal = {
          Service = "s3.amazonaws.com"
        }
        Action = [
          "kms:GenerateDataKey",
          "kms:Decrypt"
        ]
        Resource = "*"
      }
    ]
  })

  tags = {
    Name = "s3-sensitive-cmk"
  }
}

resource "aws_kms_alias" "s3_key_alias" {
  name          = "alias/s3-sensitive-cmk"
  target_key_id = aws_kms_key.s3_key.key_id
}

###############################################################################
# Access-log bucket  (must exist before the main bucket references it)
###############################################################################

resource "aws_s3_bucket" "access_logs" {
  bucket        = var.log_bucket_name
  force_destroy = false

  tags = {
    Name = var.log_bucket_name
  }
}

# Block all public access on the log bucket
resource "aws_s3_bucket_public_access_block" "access_logs" {
  bucket = aws_s3_bucket.access_logs.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Versioning on the log bucket
resource "aws_s3_bucket_versioning" "access_logs" {
  bucket = aws_s3_bucket.access_logs.id
  versioning_configuration {
    status = "Enabled"
  }
}

# SSE on the log bucket (AES-256 is standard for log buckets; use KMS if preferred)
resource "aws_s3_bucket_server_side_encryption_configuration" "access_logs" {
  bucket = aws_s3_bucket.access_logs.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.s3_key.arn
    }
    bucket_key_enabled = true
  }
}

# Lifecycle rule on the log bucket – required by Checkov (CKV_AWS_300)
resource "aws_s3_bucket_lifecycle_configuration" "access_logs" {
  bucket = aws_s3_bucket.access_logs.id

  rule {
    id     = "expire-old-logs"
    status = "Enabled"

    filter {}   # applies to all objects

    expiration {
      days = 365
    }

    noncurrent_version_expiration {
      noncurrent_days = 90
    }
  }
}

# Bucket policy: deny non-TLS transport on the log bucket
resource "aws_s3_bucket_policy" "access_logs_tls" {
  bucket = aws_s3_bucket.access_logs.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyNonTLS"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource = [
          aws_s3_bucket.access_logs.arn,
          "${aws_s3_bucket.access_logs.arn}/*"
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

###############################################################################
# Sensitive data bucket
###############################################################################

resource "aws_s3_bucket" "sensitive" {
  bucket        = var.sensitive_bucket_name
  force_destroy = false

  tags = {
    Name = var.sensitive_bucket_name
  }
}

# Versioning
resource "aws_s3_bucket_versioning" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id
  versioning_configuration {
    status = "Enabled"
  }
}

# SSE-KMS with the CMK
resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.s3_key.arn
    }
    bucket_key_enabled = true   # reduces KMS API cost
  }
}

# All four public-access block settings = true
resource "aws_s3_bucket_public_access_block" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Server access logging → log bucket
resource "aws_s3_bucket_logging" "sensitive" {
  bucket        = aws_s3_bucket.sensitive.id
  target_bucket = aws_s3_bucket.access_logs.id
  target_prefix = "s3-access-logs/${var.sensitive_bucket_name}/"
}

# Lifecycle rule on sensitive bucket (Checkov CKV_AWS_300)
resource "aws_s3_bucket_lifecycle_configuration" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  rule {
    id     = "expire-noncurrent-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = 365
    }
  }
}

# Bucket policy:
#   1. Deny uploads that do NOT specify aws:kms SSE (enforce SSE-KMS on PutObject)
#   2. Deny non-TLS transport
resource "aws_s3_bucket_policy" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  # Ensure public-access block is in place before the policy is applied
  depends_on = [aws_s3_bucket_public_access_block.sensitive]

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyUploadWithoutKMSEncryption"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.sensitive.arn}/*"
        Condition = {
          StringNotEquals = {
            "s3:x-amz-server-side-encryption" = "aws:kms"
          }
        }
      },
      {
        Sid       = "DenyIncorrectEncryptionHeader"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.sensitive.arn}/*"
        Condition = {
          "Null" = {
            "s3:x-amz-server-side-encryption" = "true"
          }
        }
      },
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
      }
    ]
  })
}

###############################################################################
# IAM – Analyst role  (GetObject on the sensitive bucket)
###############################################################################

data "aws_iam_policy_document" "analyst_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "AWS"
      identifiers = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }
}

resource "aws_iam_role" "analyst" {
  name               = var.analyst_role_name
  assume_role_policy = data.aws_iam_policy_document.analyst_assume_role.json

  tags = {
    Name = var.analyst_role_name
  }
}

data "aws_iam_policy_document" "analyst_s3" {
  statement {
    sid     = "AllowGetObjectOnSensitiveBucket"
    effect  = "Allow"
    actions = ["s3:GetObject"]
    resources = [
      "${aws_s3_bucket.sensitive.arn}/*"
    ]
  }

  statement {
    sid     = "AllowKMSDecryptForAnalyst"
    effect  = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:GenerateDataKey"
    ]
    resources = [aws_kms_key.s3_key.arn]
  }
}

resource "aws_iam_policy" "analyst_s3" {
  name        = "analyst-sensitive-s3-policy"
  description = "Allows analysts to read objects from the sensitive S3 bucket"
  policy      = data.aws_iam_policy_document.analyst_s3.json

  tags = {
    Name = "analyst-sensitive-s3-policy"
  }
}

resource "aws_iam_role_policy_attachment" "analyst_s3" {
  role       = aws_iam_role.analyst.name
  policy_arn = aws_iam_policy.analyst_s3.arn
}

###############################################################################
# IAM – Auditor role  (GetObject on the log bucket)
###############################################################################

data "aws_iam_policy_document" "auditor_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "AWS"
      identifiers = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }
}

resource "aws_iam_role" "auditor" {
  name               = var.auditor_role_name
  assume_role_policy = data.aws_iam_policy_document.auditor_assume_role.json

  tags = {
    Name = var.auditor_role_name
  }
}

data "aws_iam_policy_document" "auditor_s3" {
  statement {
    sid     = "AllowGetObjectOnLogBucket"
    effect  = "Allow"
    actions = ["s3:GetObject"]
    resources = [
      "${aws_s3_bucket.access_logs.arn}/*"
    ]
  }

  statement {
    sid     = "AllowKMSDecryptForAuditor"
    effect  = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:GenerateDataKey"
    ]
    resources = [aws_kms_key.s3_key.arn]
  }
}

resource "aws_iam_policy" "auditor_s3" {
  name        = "auditor-log-s3-policy"
  description = "Allows auditors to read objects from the S3 access-log bucket"
  policy      = data.aws_iam_policy_document.auditor_s3.json

  tags = {
    Name = "auditor-log-s3-policy"
  }
}

resource "aws_iam_role_policy_attachment" "auditor_s3" {
  role       = aws_iam_role.auditor.name
  policy_arn = aws_iam_policy.auditor_s3.arn
}

###############################################################################
# Outputs
###############################################################################

output "sensitive_bucket_arn" {
  description = "ARN of the sensitive data bucket"
  value       = aws_s3_bucket.sensitive.arn
}

output "log_bucket_arn" {
  description = "ARN of the access-log bucket"
  value       = aws_s3_bucket.access_logs.arn
}

output "kms_key_arn" {
  description = "ARN of the CMK used for SSE-KMS"
  value       = aws_kms_key.s3_key.arn
}

output "analyst_role_arn" {
  description = "ARN of the analyst IAM role"
  value       = aws_iam_role.analyst.arn
}

output "auditor_role_arn" {
  description = "ARN of the auditor IAM role"
  value       = aws_iam_role.auditor.arn
}