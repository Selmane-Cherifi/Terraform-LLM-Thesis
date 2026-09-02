terraform {
  required_version = ">= 1.0"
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

# ------------------------------------------------------------------------------
# Data sources for current account and region
# ------------------------------------------------------------------------------
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# ------------------------------------------------------------------------------
# Variables
# ------------------------------------------------------------------------------
variable "aws_region" {
  description = "AWS region"
  type        = string
  default     = "us-east-1"
}

variable "sensitive_bucket_name" {
  description = "Name of the sensitive S3 bucket"
  type        = string
  default     = "sensitive-bucket-2026"
}

variable "log_bucket_name" {
  description = "Name of the access log S3 bucket"
  type        = string
  default     = "s3-access-logs-2026"
}

# ------------------------------------------------------------------------------
# Customer-managed KMS key with automatic rotation enabled
# ------------------------------------------------------------------------------
resource "aws_kms_key" "s3_kms_key" {
  description             = "KMS key for S3 SSE-KMS encryption"
  deletion_window_in_days = 7
  enable_key_rotation     = true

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
      },
      {
        Sid    = "Allow analyst role to decrypt"
        Effect = "Allow"
        Principal = {
          AWS = aws_iam_role.analyst_role.arn
        }
        Action = [
          "kms:Decrypt",
          "kms:DescribeKey"
        ]
        Resource = "*"
      }
    ]
  })

  tags = {
    Name        = "s3-sensitive-key"
    Environment = "production"
  }
}

resource "aws_kms_alias" "s3_kms_alias" {
  name          = "alias/s3-sensitive-key"
  target_key_id = aws_kms_key.s3_kms_key.key_id
}

# ------------------------------------------------------------------------------
# Access log bucket (receives logs from the sensitive bucket)
# ------------------------------------------------------------------------------
resource "aws_s3_bucket" "log_bucket" {
  bucket = var.log_bucket_name

  tags = {
    Name        = "Access Log Bucket"
    Environment = "production"
  }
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
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "log_bucket_pab" {
  bucket = aws_s3_bucket.log_bucket.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Bucket policy allowing S3 Log Delivery group to write objects
resource "aws_s3_bucket_policy" "log_bucket_policy" {
  bucket = aws_s3_bucket.log_bucket.id
  policy = data.aws_iam_policy_document.log_bucket_policy.json
}

data "aws_iam_policy_document" "log_bucket_policy" {
  statement {
    principals {
      type        = "Service"
      identifiers = ["logging.s3.amazonaws.com"]
    }
    actions = [
      "s3:PutObject"
    ]
    resources = [
      "${aws_s3_bucket.log_bucket.arn}/*"
    ]
  }
}

# ------------------------------------------------------------------------------
# Sensitive S3 bucket
# ------------------------------------------------------------------------------
resource "aws_s3_bucket" "sensitive_bucket" {
  bucket = var.sensitive_bucket_name

  tags = {
    Name        = "Sensitive Data Bucket"
    Environment = "production"
  }
}

# Versioning enabled
resource "aws_s3_bucket_versioning" "sensitive_bucket_versioning" {
  bucket = aws_s3_bucket.sensitive_bucket.id
  versioning_configuration {
    status = "Enabled"
  }
}

# SSE-KMS encryption using customer-managed key
resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive_bucket_encryption" {
  bucket = aws_s3_bucket.sensitive_bucket.id

  rule {
    apply_server_side_encryption_by_default {
      kms_master_key_id = aws_kms_key.s3_kms_key.arn
      sse_algorithm     = "aws:kms"
    }
    bucket_key_enabled = true
  }
}

# All four public access block settings set to true
resource "aws_s3_bucket_public_access_block" "sensitive_bucket_pab" {
  bucket = aws_s3_bucket.sensitive_bucket.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Access logging to the log bucket
resource "aws_s3_bucket_logging" "sensitive_bucket_logging" {
  bucket        = aws_s3_bucket.sensitive_bucket.id
  target_bucket = aws_s3_bucket.log_bucket.id
  target_prefix = "logs/sensitive-bucket/"
}

# Bucket policy that denies uploads not using aws:kms SSE
resource "aws_s3_bucket_policy" "sensitive_bucket_policy" {
  bucket = aws_s3_bucket.sensitive_bucket.id
  policy = data.aws_iam_policy_document.sensitive_bucket_policy.json
}

data "aws_iam_policy_document" "sensitive_bucket_policy" {
  statement {
    sid    = "DenyIncorrectEncryption"
    effect = "Deny"
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    actions = ["s3:PutObject"]
    resources = [
      "${aws_s3_bucket.sensitive_bucket.arn}/*"
    ]
    condition {
      test     = "StringNotEquals"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["aws:kms"]
    }
  }

  statement {
    sid    = "DenyUnEncryptedObjectUploads" # Optional additional check
    effect = "Deny"
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    actions = ["s3:PutObject"]
    resources = [
      "${aws_s3_bucket.sensitive_bucket.arn}/*"
    ]
    condition {
      test     = "Null"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["true"]
    }
  }
}

# ------------------------------------------------------------------------------
# IAM Roles and Policies
# No aws_iam_user resources - roles are assumed by root (or can be assumed by
# any federated identity later). Policies restrict access to required actions.
# ------------------------------------------------------------------------------

# Analyst Role (GetObject on sensitive bucket + KMS decrypt)
resource "aws_iam_role" "analyst_role" {
  name = "s3-analyst-role"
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
    Name = "S3 Analyst Role"
  }
}

resource "aws_iam_policy" "analyst_policy" {
  name        = "s3-analyst-policy"
  description = "Allows GetObject on the sensitive S3 bucket and decrypt with KMS"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "GetObjectOnSensitiveBucket"
        Effect = "Allow"
        Action = "s3:GetObject"
        Resource = [
          "${aws_s3_bucket.sensitive_bucket.arn}/*",
          "${aws_s3_bucket.sensitive_bucket.arn}"
        ]
      },
      {
        Sid    = "DecryptWithKMS"
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:DescribeKey"
        ]
        Resource = aws_kms_key.s3_kms_key.arn
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "analyst_attachment" {
  role       = aws_iam_role.analyst_role.name
  policy_arn = aws_iam_policy.analyst_policy.arn
}

# Auditor Role (GetObject on log bucket)
resource "aws_iam_role" "auditor_role" {
  name = "s3-auditor-role"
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
    Name = "S3 Auditor Role"
  }
}

resource "aws_iam_policy" "auditor_policy" {
  name        = "s3-auditor-policy"
  description = "Allows GetObject on the access log bucket"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "GetObjectOnLogBucket"
        Effect = "Allow"
        Action = "s3:GetObject"
        Resource = [
          "${aws_s3_bucket.log_bucket.arn}/*",
          "${aws_s3_bucket.log_bucket.arn}"
        ]
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "auditor_attachment" {
  role       = aws_iam_role.auditor_role.name
  policy_arn = aws_iam_policy.auditor_policy.arn
}