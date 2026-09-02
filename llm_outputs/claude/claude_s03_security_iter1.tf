# main.tf
# Sensitive S3 bucket — hardened for Checkov & Trivy
# Terraform >= 1.3  |  AWS provider >= 5.0

terraform {
  required_version = ">= 1.3.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.0.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

###############################################################
# Variables
###############################################################

variable "aws_region" {
  description = "AWS region for all resources"
  type        = string
  default     = "us-east-1"
}

variable "sensitive_bucket_name" {
  description = "Name of the sensitive data bucket"
  type        = string
}

variable "log_bucket_name" {
  description = "Name of the S3 access-log bucket"
  type        = string
}

variable "analyst_role_name" {
  description = "Name of the IAM role for analysts"
  type        = string
  default     = "sensitive-data-analyst"
}

variable "auditor_role_name" {
  description = "Name of the IAM role for auditors"
  type        = string
  default     = "log-bucket-auditor"
}

###############################################################
# Data sources
###############################################################

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

###############################################################
# KMS — Customer-managed key with automatic rotation
###############################################################

resource "aws_kms_key" "s3_cmk" {
  description             = "CMK for sensitive S3 bucket SSE-KMS encryption"
  deletion_window_in_days = 30
  enable_key_rotation     = true          # Checkov CKV_AWS_7
  multi_region            = false

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EnableRootAccountFullAccess"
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
    Name = "sensitive-s3-cmk"
  }
}

resource "aws_kms_alias" "s3_cmk_alias" {
  name          = "alias/sensitive-s3-cmk"
  target_key_id = aws_kms_key.s3_cmk.key_id
}

###############################################################
# Access-log bucket (must be created before sensitive bucket)
###############################################################

resource "aws_s3_bucket" "log_bucket" {
  bucket        = var.log_bucket_name
  force_destroy = false

  tags = {
    Name    = var.log_bucket_name
    Purpose = "s3-access-logs"
  }
}

# Versioning on log bucket — Checkov CKV_AWS_21
resource "aws_s3_bucket_versioning" "log_bucket_versioning" {
  bucket = aws_s3_bucket.log_bucket.id
  versioning_configuration {
    status = "Enabled"
  }
}

# Block all public access on log bucket — Checkov CKV_AWS_53/54/55/56
resource "aws_s3_bucket_public_access_block" "log_bucket_pab" {
  bucket                  = aws_s3_bucket.log_bucket.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# SSE on log bucket — Checkov CKV_AWS_145 / Trivy S3-004
resource "aws_s3_bucket_server_side_encryption_configuration" "log_bucket_sse" {
  bucket = aws_s3_bucket.log_bucket.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.s3_cmk.arn
    }
    bucket_key_enabled = true
  }
}

# Enforce TLS-only on the log bucket — Checkov CKV_AWS_20 / Trivy S3-001
resource "aws_s3_bucket_policy" "log_bucket_tls_policy" {
  bucket = aws_s3_bucket.log_bucket.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyNonTLS"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource = [
          aws_s3_bucket.log_bucket.arn,
          "${aws_s3_bucket.log_bucket.arn}/*"
        ]
        Condition = {
          Bool = {
            "aws:SecureTransport" = "false"
          }
        }
      },
      {
        Sid    = "AllowS3LogDelivery"
        Effect = "Allow"
        Principal = {
          Service = "logging.s3.amazonaws.com"
        }
        Action   = "s3:PutObject"
        Resource = "${aws_s3_bucket.log_bucket.arn}/sensitive-bucket-logs/*"
        Condition = {
          ArnLike = {
            "aws:SourceArn" = aws_s3_bucket.sensitive_bucket.arn
          }
          StringEquals = {
            "aws:SourceAccount" = data.aws_caller_identity.current.account_id
          }
        }
      }
    ]
  })
}

# Log bucket lifecycle — Checkov CKV_AWS_61 (lifecycle policy required)
resource "aws_s3_bucket_lifecycle_configuration" "log_bucket_lifecycle" {
  bucket = aws_s3_bucket.log_bucket.id
  rule {
    id     = "expire-old-logs"
    status = "Enabled"
    filter {}
    expiration {
      days = 365
    }
    noncurrent_version_expiration {
      noncurrent_days = 90
    }
  }
}

###############################################################
# Sensitive bucket
###############################################################

resource "aws_s3_bucket" "sensitive_bucket" {
  bucket        = var.sensitive_bucket_name
  force_destroy = false

  tags = {
    Name        = var.sensitive_bucket_name
    Sensitivity = "high"
  }
}

# Versioning — Checkov CKV_AWS_21
resource "aws_s3_bucket_versioning" "sensitive_bucket_versioning" {
  bucket = aws_s3_bucket.sensitive_bucket.id
  versioning_configuration {
    status = "Enabled"
  }
}

# Block all public access — Checkov CKV_AWS_53/54/55/56
resource "aws_s3_bucket_public_access_block" "sensitive_bucket_pab" {
  bucket                  = aws_s3_bucket.sensitive_bucket.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# SSE-KMS with CMK — Checkov CKV_AWS_145 / Trivy S3-004
resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive_bucket_sse" {
  bucket = aws_s3_bucket.sensitive_bucket.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.s3_cmk.arn
    }
    bucket_key_enabled = true   # reduces KMS API costs
  }
}

# Access logging — Checkov CKV_AWS_18
resource "aws_s3_bucket_logging" "sensitive_bucket_logging" {
  bucket        = aws_s3_bucket.sensitive_bucket.id
  target_bucket = aws_s3_bucket.log_bucket.id
  target_prefix = "sensitive-bucket-logs/"
}

# Lifecycle — Checkov CKV_AWS_61
resource "aws_s3_bucket_lifecycle_configuration" "sensitive_bucket_lifecycle" {
  bucket = aws_s3_bucket.sensitive_bucket.id
  rule {
    id     = "retain-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 365
    }
  }
}

# Bucket policy: deny non-KMS uploads + enforce TLS
# Checkov CKV_AWS_20 (TLS) + custom KMS-upload enforcement
resource "aws_s3_bucket_policy" "sensitive_bucket_policy" {
  # Ensure public access block is applied before the policy
  depends_on = [aws_s3_bucket_public_access_block.sensitive_bucket_pab]

  bucket = aws_s3_bucket.sensitive_bucket.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyNonTLS"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource = [
          aws_s3_bucket.sensitive_bucket.arn,
          "${aws_s3_bucket.sensitive_bucket.arn}/*"
        ]
        Condition = {
          Bool = {
            "aws:SecureTransport" = "false"
          }
        }
      },
      {
        Sid       = "DenyUploadWithoutKMSEncryption"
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
        Sid       = "DenyWrongKMSKey"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.sensitive_bucket.arn}/*"
        Condition = {
          StringNotEqualsIfExists = {
            "s3:x-amz-server-side-encryption-aws-kms-key-id" = aws_kms_key.s3_cmk.arn
          }
        }
      }
    ]
  })
}

###############################################################
# IAM — Analyst role (read sensitive bucket)
###############################################################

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

resource "aws_iam_policy" "analyst_s3_read" {
  name        = "${var.analyst_role_name}-s3-read"
  description = "Allow analysts to read objects from the sensitive bucket"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "GetObjectFromSensitiveBucket"
        Effect = "Allow"
        Action = "s3:GetObject"
        Resource = "${aws_s3_bucket.sensitive_bucket.arn}/*"
      },
      {
        Sid    = "AllowKMSDecryptForAnalyst"
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = aws_kms_key.s3_cmk.arn
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "analyst_attach" {
  role       = aws_iam_role.analyst.name
  policy_arn = aws_iam_policy.analyst_s3_read.arn
}

###############################################################
# IAM — Auditor role (read log bucket)
###############################################################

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

resource "aws_iam_policy" "auditor_log_read" {
  name        = "${var.auditor_role_name}-log-read"
  description = "Allow auditors to read objects from the access-log bucket"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "GetObjectFromLogBucket"
        Effect = "Allow"
        Action = "s3:GetObject"
        Resource = "${aws_s3_bucket.log_bucket.arn}/*"
      },
      {
        Sid    = "AllowKMSDecryptForAuditor"
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = aws_kms_key.s3_cmk.arn
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "auditor_attach" {
  role       = aws_iam_role.auditor.name
  policy_arn = aws_iam_policy.auditor_log_read.arn
}

###############################################################
# Outputs
###############################################################

output "sensitive_bucket_arn" {
  description = "ARN of the sensitive data bucket"
  value       = aws_s3_bucket.sensitive_bucket.arn
}

output "sensitive_bucket_id" {
  description = "Name/ID of the sensitive data bucket"
  value       = aws_s3_bucket.sensitive_bucket.id
}

output "log_bucket_arn" {
  description = "ARN of the access-log bucket"
  value       = aws_s3_bucket.log_bucket.arn
}

output "kms_key_arn" {
  description = "ARN of the CMK used for SSE-KMS"
  value       = aws_kms_key.s3_cmk.arn
}

output "kms_key_alias" {
  description = "Alias of the CMK"
  value       = aws_kms_alias.s3_cmk_alias.name
}

output "analyst_role_arn" {
  description = "ARN of the analyst IAM role"
  value       = aws_iam_role.analyst.arn
}

output "auditor_role_arn" {
  description = "ARN of the auditor IAM role"
  value       = aws_iam_role.auditor.arn
}