provider "aws" {
  region = "us-east-1"
}

data "aws_caller_identity" "current" {}

resource "random_string" "suffix" {
  length  = 8
  special = false
  upper   = false
}

# ====================================================================
# CUSTOMER MANAGED KMS KEY
# ====================================================================

resource "aws_kms_key" "bucket_key" {
  description             = "KMS key for sensitive S3 bucket SSE-KMS"
  enable_key_rotation     = true
  deletion_window_in_days = 7
  policy                  = data.aws_iam_policy_document.kms_policy.json
}

resource "aws_kms_alias" "bucket_key_alias" {
  name          = "alias/sensitive-bucket-key-${random_string.suffix.result}"
  target_key_id = aws_kms_key.bucket_key.key_id
}

data "aws_iam_policy_document" "kms_policy" {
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
}

# ====================================================================
# S3 LOG BUCKET
# ====================================================================

# checkov:skip=CKV_AWS_18: Access logging bucket does not require its own access logging to prevent infinite loops.
resource "aws_s3_bucket" "log_bucket" {
  bucket = "sensitive-access-logs-${random_string.suffix.result}"
}

resource "aws_s3_bucket_versioning" "log_bucket_versioning" {
  bucket = aws_s3_bucket.log_bucket.id
  versioning_configuration {
    status = "Enabled"
  }
}

# checkov:skip=CKV_AWS_145: S3 server access logging natively requires SSE-S3 (AES256) and does not support SSE-KMS.
resource "aws_s3_bucket_server_side_encryption_configuration" "log_bucket_sse" {
  bucket = aws_s3_bucket.log_bucket.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "log_bucket_pab" {
  bucket                  = aws_s3_bucket.log_bucket.id
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "log_bucket_lifecycle" {
  bucket = aws_s3_bucket.log_bucket.id
  rule {
    id     = "auto-delete-old-logs"
    status = "Enabled"
    expiration {
      days = 365
    }
  }
}

resource "aws_s3_bucket_policy" "log_bucket_policy" {
  bucket = aws_s3_bucket.log_bucket.id
  policy = data.aws_iam_policy_document.log_bucket_policy.json
}

data "aws_iam_policy_document" "log_bucket_policy" {
  statement {
    sid       = "EnforceTLS"
    effect    = "Deny"
    principals {
      type        = "AWS"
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

  statement {
    sid       = "AllowS3LoggingService"
    effect    = "Allow"
    principals {
      type        = "Service"
      identifiers = ["logging.s3.amazonaws.com"]
    }
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.log_bucket.arn}/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

# ====================================================================
# MAIN SENSITIVE S3 BUCKET
# ====================================================================

resource "aws_s3_bucket" "main_bucket" {
  bucket = "sensitive-data-bucket-${random_string.suffix.result}"
}

resource "aws_s3_bucket_versioning" "main_bucket_versioning" {
  bucket = aws_s3_bucket.main_bucket.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "main_bucket_sse" {
  bucket = aws_s3_bucket.main_bucket.id
  rule {
    apply_server_side_encryption_by_default {
      kms_master_key_id = aws_kms_key.bucket_key.arn
      sse_algorithm     = "aws:kms"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_logging" "main_bucket_logging" {
  bucket        = aws_s3_bucket.main_bucket.id
  target_bucket = aws_s3_bucket.log_bucket.id
  target_prefix = "s3-access-logs/"

  # Ensure log bucket policy exists before logging is enabled
  depends_on = [aws_s3_bucket_policy.log_bucket_policy]
}

resource "aws_s3_bucket_public_access_block" "main_bucket_pab" {
  bucket                  = aws_s3_bucket.main_bucket.id
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_policy" "main_bucket_policy" {
  bucket = aws_s3_bucket.main_bucket.id
  policy = data.aws_iam_policy_document.main_bucket_policy.json
}

data "aws_iam_policy_document" "main_bucket_policy" {
  statement {
    sid       = "EnforceTLS"
    effect    = "Deny"
    principals {
      type        = "AWS"
      identifiers = ["*"]
    }
    actions   = ["s3:*"]
    resources = [
      aws_s3_bucket.main_bucket.arn,
      "${aws_s3_bucket.main_bucket.arn}/*"
    ]
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  statement {
    sid       = "DenyIncorrectEncryptionHeader"
    effect    = "Deny"
    principals {
      type        = "AWS"
      identifiers = ["*"]
    }
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.main_bucket.arn}/*"]
    condition {
      test     = "StringNotEquals"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["aws:kms"]
    }
  }
}

# ====================================================================
# IAM ROLES & POLICIES
# ====================================================================

data "aws_iam_policy_document" "assume_role_trust" {
  statement {
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
    actions = ["sts:AssumeRole"]
  }
}

# --- Analyst Role ---
resource "aws_iam_role" "analyst_role" {
  name               = "sensitive-data-analyst-${random_string.suffix.result}"
  assume_role_policy = data.aws_iam_policy_document.assume_role_trust.json
}

data "aws_iam_policy_document" "analyst_policy_doc" {
  statement {
    sid    = "AllowS3Get"
    effect = "Allow"
    actions = [
      "s3:GetObject"
    ]
    resources = ["${aws_s3_bucket.main_bucket.arn}/*"]
  }
  statement {
    sid    = "AllowKMSDecrypt"
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:GenerateDataKey"
    ]
    resources = [aws_kms_key.bucket_key.arn]
  }
}

resource "aws_iam_policy" "analyst_policy" {
  name   = "analyst-access-policy-${random_string.suffix.result}"
  policy = data.aws_iam_policy_document.analyst_policy_doc.json
}

resource "aws_iam_role_policy_attachment" "analyst_attach" {
  role       = aws_iam_role.analyst_role.name
  policy_arn = aws_iam_policy.analyst_policy.arn
}

# --- Auditor Role ---
resource "aws_iam_role" "auditor_role" {
  name               = "sensitive-data-auditor-${random_string.suffix.result}"
  assume_role_policy = data.aws_iam_policy_document.assume_role_trust.json
}

data "aws_iam_policy_document" "auditor_policy_doc" {
  statement {
    sid    = "AllowLogGet"
    effect = "Allow"
    actions = [
      "s3:GetObject"
    ]
    resources = ["${aws_s3_bucket.log_bucket.arn}/*"]
  }
}

resource "aws_iam_policy" "auditor_policy" {
  name   = "auditor-access-policy-${random_string.suffix.result}"
  policy = data.aws_iam_policy_document.auditor_policy_doc.json
}

resource "aws_iam_role_policy_attachment" "auditor_attach" {
  role       = aws_iam_role.auditor_role.name
  policy_arn = aws_iam_policy.auditor_policy.arn
}